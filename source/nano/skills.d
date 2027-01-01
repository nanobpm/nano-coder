/// Agent skills: folders with a `SKILL.md` that describe how to do one kind
/// of task. Port of src/skills.rs.
///
/// Only each skill's name and description go into the system prompt. The
/// model calls `load_skill` to read a skill when a task matches it, so an
/// unused skill costs one line of context.
///
/// Skills are found, in order of precedence:
/// 1. in the repository: `.agents/skills`, `.github/skills` and `.claude/skills`
///    under the git root (any depth);
/// 2. in `ai.lock` (written by spm): each locked skill, and the skills bundled
///    in each locked plugin. The pinned commit is read from the spm store
///    (`~/.spm/store`) when present, or else fetched into the nano-coder cache.
///    `spm install` is never run, because it edits the workspace;
/// 3. in the user's `~/.agents/skills`.
///
/// A later skill with the same name as an earlier one is ignored.
module nano.skills;

@safe:

import nano.arith : toLong;

import std.string : representation;
import nano.safeio : jsonText, jsonPretty;
import nano.clock : monoNow, sleepFor;
import core.time : Duration, seconds;
import nano.safeio : stopChild, stopGrace;

import nano.safeio : listDir, readBytes;

import std.algorithm : all, any, canFind, sort, startsWith, endsWith, filter, map, countUntil;
import std.array : array, join, split;
import std.conv : to;
import std.file;
import std.format : format;
import std.json;
import std.sumtype : SumType, match;
import std.path;
import std.process : environment;
import std.string : strip, stripLeft, stripRight, indexOf, lineSplitter, toLower, chomp, chompPrefix, KeepTerminator;
import std.uni : isWhite;
import nano.llm : ToolDefinition;
import nano.tools : ToolError, lossyUtf8;

enum toolName = "load_skill";
private enum skillFile = "SKILL.md";
private enum lockFile = "ai.lock";
private enum manifestFile = "ai.json";
/// Cap on the `SKILL.md` text returned by `load_skill`.
private enum maxSkillBytes = 32 * 1024;
/// Cap on the skill index in the system prompt.
private enum maxIndexBytes = 8 * 1024;
private enum maxDescriptionChars = 400;
private enum maxListedFiles = 50;
/// How deep below a skills directory to look for `SKILL.md`.
private enum maxScanDepth = 4;
private enum fetchTimeoutSecs = 120;

/// `[skills]` in config.toml.
struct SkillsConfig
{
    bool enabled = true;
    /// Skill directories relative to the git root.
    string[] dirs = [".agents/skills", ".github/skills", ".claude/skills"];
    /// User skill directories (`~/` is expanded).
    string[] userDirs = ["~/.agents/skills"];
    /// Load skills pinned in the repository's `ai.lock`.
    bool aiLock = true;
    /// Fetch `ai.lock` commits that are not in the spm store or the cache.
    bool fetch = true;
    /// Git hosts `ai.lock` entries may be fetched from (`*`: any; `file`: file:// URLs).
    string[] allowedHosts = ["github.com"];

    /// Read the `[skills]` table (absent keys keep their defaults).
    static SkillsConfig fromToml(JSONValue t) pure
    {
        SkillsConfig c;
        if (t.type != JSONType.object) return c;
        string[] strs(JSONValue v) { return v.arrayNoRef.map!(x => x.str).array; }
        if (auto v = "enabled" in t) c.enabled = v.boolean;
        if (auto v = "dirs" in t) c.dirs = strs(*v);
        if (auto v = "user_dirs" in t) c.userDirs = strs(*v);
        if (auto v = "ai_lock" in t) c.aiLock = v.boolean;
        if (auto v = "fetch" in t) c.fetch = v.boolean;
        if (auto v = "allowed_hosts" in t) c.allowedHosts = strs(*v);
        return c;
    }
}

/// Where a skill came from.
struct Source
{
    enum Kind { workspace, user, lock }
    Kind kind;
    string git, commit;

    string label() pure const
    {
        final switch (kind)
        {
        case Kind.workspace: return "repository";
        case Kind.user: return "user";
        case Kind.lock: return format("ai.lock: %s @ %s", git, commit[0 .. commit.length < 8 ? $ : 8]);
        }
    }
}

struct Skill
{
    string name;
    string description;
    /// The skill's folder (contains `SKILL.md`), canonical.
    string dir;
    Source source;
}

/// Where to look outside the repository (injectable for tests).
struct Locations
{
    string home;
    /// spm's content store (`$SPM_HOME/store`, default `~/.spm/store`).
    string spmStore;
    /// nano-coder's own checkout cache for `ai.lock` commits.
    string cache;

    static Locations fromEnv()
    {
        Locations l;
        l.home = environment.get("HOME", null);
        auto spmHome = environment.get("SPM_HOME", l.home.length ? buildPath(l.home, ".spm") : null);
        if (spmHome.length) l.spmStore = buildPath(spmHome, "store");
        version (OSX)
            auto cacheBase = l.home.length ? buildPath(l.home, "Library", "Caches") : null;
        else
            auto cacheBase = environment.get("XDG_CACHE_HOME", l.home.length ? buildPath(l.home, ".cache") : null);
        if (cacheBase.length) l.cache = buildPath(cacheBase, "nano-coder", "skills");
        return l;
    }
}

final class Skills
{
    Skill[] skills;
    /// Problems found while loading (bad lock entries, failed fetches,
    /// skills that exist but can't be read...).
    string[] warnings;
    /// Files and folders discovery failed to read. Their stat may not change
    /// when they become readable, so `stale` tries them again (issue #658).
    private Unread[] unreadable;
    private bool[string] seen;
    /// What `fingerprintIn` saw just before this set was discovered: compared
    /// with a fresh one at each turn boundary to tell whether to rediscover.
    string fingerprint;
    /// `.git/HEAD` of every candidate checkout of each `ai.lock` entry, and
    /// what they looked like before loading: a locked commit installed (or
    /// removed) later without touching `ai.lock` still shows as a change.
    private LockWatch[] lockWatch;
    private string lockPrint;

    static Skills discover(string cwd, const ref SkillsConfig config)
    {
        return discoverIn(cwd, config, Locations.fromEnv);
    }

    static Skills discoverIn(string cwd, const ref SkillsConfig config, Locations locations)
    {
        auto s = new Skills;
        // Taken first, so an edit made during discovery shows as a change next time.
        s.fingerprint = fingerprintIn(cwd, config, locations);
        auto c = canonical(cwd);
        if (c is null) c = cwd;
        auto root = gitRoot(c);
        if (root is null) root = c;
        // Confine workspace skill discovery to the repository root: a configured
        // directory that canonicalizes outside it (a symlinked `.agents/skills`)
        // is rejected.
        auto confine = canonical(root);
        foreach (dir; config.dirs) s.addDir(buildPath(root, dir), Source(Source.Kind.workspace), confine);
        if (config.aiLock) s.addLock(root, config, locations);
        foreach (dir; config.userDirs)
        {
            string path;
            if (dir.startsWith("~/"))
            {
                if (!locations.home.length) continue;
                path = buildPath(locations.home, dir[2 .. $]);
            }
            else path = dir;
            s.addDir(path, Source(Source.Kind.user), null);
        }
        return s;
    }

    private void addDir(string dir, Source source, string confine)
    {
        // Canonicalize the configured directory and keep discovery inside it, so
        // a symlinked `SKILL.md` or skill folder can't pull in an outside file.
        import nano.safeio : realPath;
        int err;
        auto root = realPath(dir, err);
        if (root is null) { failed(null, dir, err); return; }
        if (confine !is null && (!startsWithPath(root, confine) || gitBelow(root, confine))) return;
        string[] found;
        scan(root, root, 0, found);
        foreach (skillDir; found) addSkill(root, skillDir, source);
    }

    /// Add the skill in `dir`, or a warning when its `SKILL.md` can't be read.
    private void addSkill(string root, string dir, Source source)
    {
        Skill sk;
        int err;
        if (readSkill(dir, null, source, sk, err)) push(sk);
        else failed(root, buildPath(dir, skillFile), err);
    }

    /// If errno `err` means that `path` exists but can't be read, warn that the
    /// skills there are missing and have `stale` try it again. `root` is the
    /// folder `path` must stay in (null for a skills directory itself).
    private bool failed(string root, string path, int err)
    {
        if (!isProblem(err)) return false;
        warnings ~= format("skipped %s: %s", path, errnoText(err));
        unreadable ~= Unread(root, path);
        return true;
    }

    /// The stat check `test` of `path`. When the stat fails the answer is
    /// false, with a warning unless the path has just vanished.
    private bool check(string root, string path, scope bool delegate() @safe test, out bool problem)
    {
        try return test();
        catch (FileException e) { problem = failed(root, path, e.errno); return false; }
    }

    /// Folders containing `SKILL.md` under `dir`; a skill's own subfolders
    /// are not searched. What can't be read is skipped with a warning.
    private void scan(string root, string dir, size_t depth, ref string[] out_)
    {
        int err;
        const file = buildPath(dir, skillFile);
        auto sf = within(root, file, err);
        bool badFile = failed(root, file, err);
        if (sf !is null && check(root, file, () => sf.isFile, badFile)) { out_ ~= dir; return; }
        // One warning is enough for a folder that can't be entered. Otherwise
        // only this `SKILL.md` is bad: the folders next to it are still searched.
        if (depth >= maxScanDepth || (badFile && !canEnter(dir))) return;
        string[] dirs;
        try
            foreach (DirEntry e; listDir(dir, SpanMode.shallow))
            {
                if (e.name.baseName.startsWith(".") || (badFile && e.name == file)) continue;
                auto rp = within(root, e.name, err);
                failed(root, e.name, err);
                bool problem;
                if (rp !is null && check(root, e.name, () => rp.isDir, problem)) dirs ~= rp;
            }
        catch (FileException e)
        {
            failed(root, dir, e.errno);
            return;
        }
        dirs.sort();
        foreach (sub; dirs) scan(root, sub, depth + 1, out_);
    }

    private void push(Skill sk) pure
    {
        if (sk.name in seen) return;
        seen[sk.name] = true;
        skills ~= sk;
    }

    private void addLock(string root, const ref SkillsConfig config, Locations locations)
    {
        auto lockPath = buildPath(root, lockFile);
        if (!lockPath.exists || !lockPath.isFile)
        {
            auto manifest = buildPath(root, manifestFile);
            if (manifest.exists && manifest.isFile)
                warnings ~= format("%s has no %s next to it, so its skills are not loaded (run spm to pin them)",
                    manifestFile, lockFile);
            return;
        }
        JSONValue lock;
        try lock = parseJSON(readText(lockPath));
        catch (Exception e) { warnings ~= format("%s: %s", lockFile, e.msg); return; }
        foreach (kind; ["skills", "plugins"])
        {
            if (lock.type != JSONType.object || kind !in lock) continue;
            auto table = lock[kind];
            if (table.type != JSONType.object) { warnings ~= format("%s: `%s` must be a table", lockFile, kind); continue; }
            // BTreeMap order, as in Rust.
            auto names = table.objectNoRef.keys.sort.array;
            foreach (name; names)
            {
                try loadLocked(name, table[name], kind == "plugins", config, locations);
                catch (Exception e)
                    warnings ~= format("%s %s `%s`: %s", lockFile, kind == "plugins" ? "plugin" : "skill", name, e.msg);
            }
        }
    }

    private void loadLocked(string name, JSONValue entry, bool isPlugin, const ref SkillsConfig config,
            Locations locations)
    {
        auto locked = Locked.parse(entry);
        locked.validate(name);
        // Watch the candidate checkouts before loading, so an install racing
        // discovery still shows as a change next turn.
        foreach (base; [locations.spmStore, locations.cache])
            if (base.length)
                watch(LockWatch(FileWatch(buildPath(base, locked.store, ".git", "HEAD"))));
        auto checkout = canonical(checkoutFor(locked, config, locations));
        if (checkout is null) throw new Exception("checkout is missing");
        auto rel = locked.path.length ? locked.path : ".";
        // Watch the logical files before any early exit, so creating or
        // restoring them (HEAD unchanged) still shows as a change.
        auto logical = buildPath(checkout, rel);
        watch(LockWatch(FileWatch(isPlugin ? buildPath(logical, ".claude-plugin", "plugin.json")
            : buildPath(logical, skillFile))));
        auto content = within(checkout, buildPath(checkout, rel));
        if (content is null) throw new Exception(format("path `%s` is missing or outside the checkout", rel));
        auto source = Source(Source.Kind.lock, locked.git, locked.commit);
        if (!isPlugin)
        {
            auto sf = within(checkout, buildPath(content, skillFile));
            if (sf is null)
                throw new Exception(format("no %s inside the checkout at the locked path", skillFile));
            // The checkout's working tree may change without HEAD moving.
            if (sf != buildPath(logical, skillFile)) watch(LockWatch(FileWatch(sf)));
            Skill sk;
            int err;
            if (!readSkill(content, name, source, sk, err))
            {
                if (!isProblem(err)) throw new Exception(format("no %s in the locked path", skillFile));
                // The logical path, so the retry follows a repointed symlink.
                unreadable ~= Unread(checkout, buildPath(logical, skillFile));
                throw new Exception(format("can't read %s: %s", sf, errnoText(err)));
            }
            push(sk);
            return;
        }
        auto skillsRel = pluginSkillsDir(content);
        // Watched even when missing, so recreating the folder is a change.
        watch(LockWatch(PluginWatch(checkout, buildPath(content, skillsRel))));
        auto skillsDir = within(checkout, buildPath(content, skillsRel));
        if (skillsDir is null || !skillsDir.isDir) return;
        auto dirs = listDir(skillsDir, SpanMode.shallow).map!(e => e.name).array.sort.array;
        foreach (d; dirs)
        {
            int err;
            auto rp = within(checkout, d, err);
            failed(checkout, d, err);
            if (rp is null) continue;
            const file = buildPath(rp, skillFile);
            auto sf = within(checkout, file, err);
            failed(checkout, file, err);
            if (sf !is null) addSkill(checkout, rp, source);
        }
    }

    /// True when the skill files on disk no longer match what this set was
    /// discovered from (stat only: reads no `SKILL.md`), or something that
    /// couldn't be read then can be now.
    bool stale(string cwd, const ref SkillsConfig config, Locations locations) const
    {
        if (fingerprintIn(cwd, config, locations) != fingerprint) return true;
        import std.array : appender;
        auto now = appender!string;
        foreach (w; lockWatch) now ~= watchLine(w);
        return now[] != lockPrint || unreadable.any!retryWorks;
    }

    private void watch(LockWatch w)
    {
        lockWatch ~= w;
        lockPrint ~= watchLine(w);
    }

    bool empty() pure const { return skills.length == 0; }

    string[] names() pure const { return skills.map!(s => s.name.idup).array; }

    /// The skill index appended to the system prompt (empty without skills).
    string renderIndex() pure const
    {
        if (!skills.length) return "";
        string out_ = "\n\n# Skills\n\nSkills are instructions for specific kinds of task. When a task matches a skill below, "
            ~ "call `" ~ toolName ~ "` with its name and follow what it says before you start. Load only the skills that apply.\n";
        long budget = toLong(maxIndexBytes) - toLong(out_.length);
        string[] omitted;
        foreach (s; skills)
        {
            auto line = format("\n- `%s`: %s", s.name, s.description);
            if (toLong(line.length) > budget) { omitted ~= "`" ~ s.name ~ "`"; continue; }
            budget -= line.length;
            out_ ~= line;
        }
        if (omitted.length) out_ ~= "\n- Also (descriptions omitted for space): " ~ omitted.join(", ");
        if (out_.length > maxIndexBytes) out_ = truncateUtf8(out_, maxIndexBytes);
        return out_;
    }

    /// Run the `load_skill` tool.
    string load(JSONValue args) const
    {
        if (args.type == JSONType.string)
        {
            try args = parseJSON(args.str);
            catch (Exception) args = JSONValue(null); // a non-JSON string is reported as a missing name below
        }
        if (args.type != JSONType.object || "name" !in args || args["name"].type != JSONType.string)
            throw new ToolError(toolName ~ " needs `name`");
        auto name = args["name"].str.strip;
        auto i = skills.countUntil!(s => s.name == name);
        if (i < 0)
            throw new ToolError(format("no skill named %s; available: %s", JSONValue(name).jsonText, names.join(", ")));
        auto skill = skills[i];
        // Re-check containment at read time: SKILL.md may since have been
        // swapped for a symlink escaping the directory.
        auto file = within(skill.dir, buildPath(skill.dir, skillFile));
        if (file is null || !file.isFile)
            throw new ToolError(format("%s is not a regular file inside the skill directory", buildPath(skill.dir, skillFile)));
        auto text = lossyUtf8(readBytes(file));
        string[2][] fields;
        auto body_ = frontMatter(text, fields);
        auto out_ = format("Skill: %s\nSource: %s\nDirectory: %s\n\n%s", skill.name, skill.source.label, skill.dir,
            cap(body_.strip, maxSkillBytes));
        string[] files;
        listFiles(skill.dir, skill.dir, 0, files);
        files = files.filter!(f => f != skillFile).array;
        if (files.length)
        {
            out_ ~= "\n\nOther files in this skill (absolute paths; read them with read_file when the skill refers to them):";
            foreach (f; files[0 .. files.length < maxListedFiles ? $ : maxListedFiles])
                out_ ~= "\n- " ~ buildPath(skill.dir, f);
            if (files.length > maxListedFiles) out_ ~= format("\n- ... and %s more", files.length - maxListedFiles);
        }
        return out_;
    }
}

ToolDefinition definition() pure
{
    return ToolDefinition(toolName,
        "Load a skill: step-by-step instructions for a kind of task, listed under \"Skills\" in the system prompt. "
        ~ "Call it before starting a task that matches a skill's description, then follow the instructions.",
        parseJSON(`{"type":"object","properties":{"name":{"type":"string","description":"The skill's name, exactly as listed."}},"required":["name"]}`));
}

/// What changed between two skill sets, as `updated a; added b; removed c`
/// (empty when names and descriptions are the same).
string describeChanges(const Skills before, const Skills after) pure
{
    string[] updated, added, removed;
    foreach (a; after.skills)
    {
        auto i = before.skills.countUntil!(b => b.name == a.name);
        if (i < 0) added ~= a.name;
        else if (before.skills[i].description != a.description || before.skills[i].dir != a.dir
                || before.skills[i].source != a.source)
            updated ~= a.name;
    }
    foreach (b; before.skills)
        if (!after.skills.any!(a => a.name == b.name)) removed ~= b.name;
    string[] parts;
    if (updated.length) parts ~= "updated " ~ updated.join(", ");
    if (added.length) parts ~= "added " ~ added.join(", ");
    if (removed.length) parts ~= "removed " ~ removed.join(", ");
    return parts.join("; ");
}

/// A stat-only signature of everything `Skills.discoverIn` would read: the
/// directories it would scan (and their listings), each `SKILL.md`'s path,
/// size and mtime, and `ai.lock`/`ai.json`. Same roots, depth cap and
/// containment rules as discovery; no file contents are read. Locked
/// checkouts are pinned by commit; `Skills.stale` also watches whether
/// each one is installed.
string fingerprintIn(string cwd, const ref SkillsConfig config, Locations locations)
{
    import std.array : appender;
    auto o = appender!string;
    auto c = canonical(cwd);
    if (c is null) c = cwd;
    auto root = gitRoot(c);
    if (root is null) root = c;
    auto confine = canonical(root);
    void dirPrint(string dir, string limit)
    {
        o ~= "D\0" ~ dir ~ "\0";
        auto r = canonical(dir);
        if (r is null || (limit !is null && (!startsWithPath(r, limit) || gitBelow(r, limit)))) return;
        fingerprintScan(r, r, 0, o);
    }
    foreach (dir; config.dirs) dirPrint(buildPath(root, dir), confine);
    if (config.aiLock)
        foreach (f; [lockFile, manifestFile]) o ~= statLine(buildPath(root, f));
    foreach (dir; config.userDirs)
    {
        if (dir.startsWith("~/"))
        {
            if (locations.home.length) dirPrint(buildPath(locations.home, dir[2 .. $]), null);
        }
        else dirPrint(dir, null);
    }
    return o[];
}

/// A file whose stat is part of a locked entry's signature.
private struct FileWatch { string path; }

/// A plugin's skills folder (logical path, may be missing) inside its checkout.
private struct PluginWatch { string checkout; string dir; }

/// One watched item of a locked entry; recorded and re-checked in the same
/// order by the same `watchLine`, so an unchanged set always compares equal.
private alias LockWatch = SumType!(FileWatch, PluginWatch);

private string watchLine(const LockWatch w)
{
    return w.match!(
        (const FileWatch f) => statLine(f.path),
        (const PluginWatch p) => pluginLine(p.checkout, p.dir));
}

/// A shallow signature of a plugin skills folder with the loader's child
/// selection: every immediate child within the checkout, and its `SKILL.md`.
private string pluginLine(string checkout, string logical)
{
    auto dir = within(checkout, logical);
    bool isDir;
    try isDir = dir !is null && dir.isDir;
    catch (FileException) {} // vanished mid-check: missing now
    if (!isDir) return "m\0" ~ logical ~ "\0";
    string o = "p\0" ~ dir ~ "\0";
    string[] names;
    try names = listDir(dir, SpanMode.shallow).map!(e => e.name).array.sort.array;
    catch (FileException) return o ~ "?\0";
    foreach (d; names)
    {
        auto rp = within(checkout, d);
        if (rp is null) { o ~= "x\0" ~ d ~ "\0"; continue; }
        // The canonical folder too: a renamed symlink target is a change.
        o ~= "c\0" ~ d ~ "\0" ~ rp ~ "\0";
        auto sf = within(checkout, buildPath(rp, skillFile));
        o ~= sf is null ? "-\0" : statLine(sf);
    }
    return o;
}

private string statLine(string path)
{
    try
    {
        if (!path.exists || !path.isFile) return "-\0" ~ path ~ "\0";
        return format("F\0%s\0%s\0%s\0", path, getSize(path), timeLastModified(path).stdTime);
    }
    catch (FileException) return "?\0" ~ path ~ "\0"; // vanished mid-check: a change all the same
}

/// `scan`, recording what it looks at instead of collecting skills. A
/// skill folder is recognised from its `SKILL.md` without listing it; other
/// folders are listed once, a plain (non-symlink) entry under a canonical
/// folder is taken as canonical, and only symlinks pay for a `realpath`
/// containment check.
private void fingerprintScan(Out)(string root, string dir, size_t depth, ref Out o)
{
    // A skill folder first, as `scan` does: its siblings are never listed.
    if (auto sf = within(root, buildPath(dir, skillFile)))
    {
        bool file;
        try file = sf.isFile;
        catch (FileException) {} // vanished mid-check: not a skill now
        // The folder too: a symlinked SKILL.md's line names only its
        // target, so renaming the folder would otherwise go unseen.
        if (file) { o ~= "s\0" ~ dir ~ "\0" ~ statLine(sf); return; }
    }
    o ~= "d\0" ~ dir ~ "\0";
    if (depth >= maxScanDepth) return;
    string[] dirs;
    try
        foreach (DirEntry e; listDir(dir, SpanMode.shallow))
        {
            // A directory named SKILL.md is searched like any other.
            if (e.name.baseName.startsWith(".")) continue;
            if (!e.isSymlink) { if (e.isDir && !e.name[root.length .. $].pathSplitter.canFind(".git")) dirs ~= e.name; }
            else if (auto rp = within(root, e.name)) if (rp.isDir) dirs ~= rp;
        }
    catch (FileException) { o ~= "?\0" ~ dir ~ "\0"; return; }
    dirs.sort();
    foreach (sub; dirs) fingerprintScan(root, sub, depth + 1, o);
}

/// `SKILL.md` files read by discovery on this thread (tests check the
/// no-change path reads none).
package size_t skillFileReads;

// ---- helpers ----

/// The rp path of `p` (symlinks resolved), or null if it doesn't exist.
string canonical(string p)
{
    import nano.safeio : realPath;
    return realPath(p);
}

private bool startsWithPath(string path, string root) pure
{
    return path == root || path.startsWith(root.endsWith("/") ? root : root ~ "/");
}

/// Whether `path` (under `root`) passes through a `.git` below `root`; a
/// `.git` above `root` doesn't count (issue #374).
private bool gitBelow(string path, string root) pure
{
    return path[root.length .. $].pathSplitter.canFind(".git");
}

/// `path` canonicalized, if it exists and stays inside `root` (already canonical) and outside `.git`.
package string within(string root, string path)
{
    int err;
    return within(root, path, err);
}

/// `within`, with the errno in `err` when `path` can't be resolved (0 when it
/// can, even if it is then refused).
private string within(string root, string path, out int err)
{
    import nano.safeio : realPath;
    auto rp = realPath(path, err);
    if (rp is null || !startsWithPath(rp, root)) return null;
    // Only `.git` below the root counts: the root itself may sit under some
    // other repository's `.git` (a worker's temp directory does, issue #374).
    if (gitBelow(rp, root)) return null;
    return rp;
}

public import nano.gitroot : gitRoot;

/// Whether errno `err` hides something that exists: a missing path is
/// simply not a skill, anything else is worth telling the user.
private bool isProblem(int err) pure nothrow @nogc
{
    import core.stdc.errno : ENOENT, ENOTDIR;
    return err != 0 && err != ENOENT && err != ENOTDIR;
}

private string errnoText(int err)
{
    import std.exception : ErrnoException;
    return new ErrnoException("", err).msg.chompPrefix(" (").chomp(")");
}

/// Whether `dir` itself can be entered (so its entries can be looked at).
private bool canEnter(string dir)
{
    try return buildPath(dir, ".").isDir;
    catch (FileException) return false; // no search permission, or gone
}

/// A path discovery failed to read, and the canonical folder it must stay in
/// (null for a skills directory itself, which only has to resolve).
private struct Unread { string root; string path; }

/// Whether what made discovery skip `u` is over: it can be read, is gone, or
/// is now something discovery ignores. It applies discovery's own containment
/// and file-type checks, so it never opens a path discovery wouldn't (a FIFO
/// would block, issue #658).
private bool retryWorks(const Unread u)
{
    import nano.safeio : realPath;
    int err;
    if (u.root is null) { realPath(u.path, err); return !isProblem(err); }
    auto rp = within(u.root, u.path, err);
    if (rp is null) return !isProblem(err);
    try
    {
        if (rp.isDir) listDir(rp, SpanMode.shallow);
        else if (rp.isFile) probeRead(rp);
        return true;
    }
    catch (FileException e) return !isProblem(e.errno);
}

/// Throws a FileException (with its errno) unless `path` opens and its first
/// byte can be read. Reads at most one byte, so a huge file costs nothing.
private void probeRead(string path)
{
    import std.exception : ErrnoException;
    import std.stdio : File;
    try
    {
        auto f = File(path, "rb");
        ubyte[1] b;
        f.rawRead(b[]);
    }
    catch (ErrnoException e) throw new FileException(path, e.errno);
}

/// Read the skill in `dir`. False when it isn't one; `err` is then the
/// errno if its `SKILL.md` couldn't be read. Only a regular file is opened.
private bool readSkill(string dir, string nameOverride, Source source, out Skill sk, out int err)
{
    string text;
    const file = buildPath(dir, skillFile);
    try
    {
        if (!file.isFile) return false;
        skillFileReads++;
        text = lossyUtf8(readBytes(file));
    }
    catch (FileException e) { err = e.errno; return false; }
    string[2][] fields;
    auto body_ = frontMatter(text, fields);
    string field(string key)
    {
        foreach (f; fields) if (f[0] == key && f[1].length) return f[1];
        return null;
    }
    auto name = nameOverride.length ? nameOverride : field("name");
    if (!name.length) name = dir.baseName;
    name = name.strip;
    if (!name.length || name.any!(c => c == '/' || c == '\\' || c == '`')) return false;
    auto description = field("description");
    if (!description.length)
        foreach (l; body_.lineSplitter)
        {
            auto t = l.strip;
            if (t.length && !t.startsWith("#")) { description = t; break; }
        }
    if (!description.length) description = "(no description)";
    description = description.split.join(" ");
    if (description.to!dstring.length > maxDescriptionChars)
        description = description.to!dstring[0 .. maxDescriptionChars].to!string ~ "...";
    auto c = canonical(dir);
    sk = Skill(name, description, c !is null ? c : dir, source);
    return true;
}

/// Split YAML front matter (`---` … `---`) into top-level `key: value` pairs
/// and the body. Handles quoted values and `>` / `|` blocks.
string frontMatter(string text, out string[2][] fields) pure
{
    text = text.chompPrefix("\uFEFF");
    auto lines = text.lineSplitter!(KeepTerminator.yes).array;
    if (!lines.length || lines[0].stripRight != "---") return text;
    size_t offset = lines[0].length;
    string[] yaml;
    bool closed;
    foreach (line; lines[1 .. $])
    {
        offset += line.length;
        if (line.stripRight == "---") { closed = true; break; }
        yaml ~= line.stripRight("\r\n");
    }
    if (!closed) return text;
    string blockKey;
    bool literal, inBlock;
    foreach (line; yaml)
    {
        bool indented = line.length && (line[0] == ' ' || line[0] == '\t');
        if (indented)
        {
            if (inBlock)
                foreach (ref f; fields)
                    if (f[0] == blockKey)
                    {
                        if (f[1].length) f[1] ~= literal ? "\n" : " ";
                        f[1] ~= line.strip;
                        break;
                    }
            continue;
        }
        inBlock = false;
        auto colon = line.indexOf(':');
        if (colon < 0) continue;
        auto key = line[0 .. colon].strip;
        auto value = line[colon + 1 .. $].strip;
        if (["", ">", ">-", ">+", "|", "|-", "|+"].canFind(value))
        {
            inBlock = true;
            blockKey = key;
            literal = value.startsWith("|");
            fields ~= [key, ""];
            continue;
        }
        if (value.length >= 2 && ((value[0] == '"' && value[$ - 1] == '"') || (value[0] == '\'' && value[$ - 1] == '\'')))
            value = value[1 .. $ - 1];
        fields ~= [key, value];
    }
    return text[offset < text.length ? offset : $ .. $];
}

private string truncateUtf8(string s, size_t max) pure
{
    if (s.length <= max) return s;
    auto end = max;
    while (end > 0 && (s[end] & 0xC0) == 0x80) end--;
    return s[0 .. end];
}

private string cap(string text, size_t max) pure
{
    if (text.length <= max) return text;
    auto total = text.length;
    for (auto end = max;; end--)
    {
        while (end > 0 && (text[end] & 0xC0) == 0x80) end--;
        auto out_ = format("%s\n\n[... truncated: %s of %s bytes shown; read the rest with read_file]", text[0 .. end], end, total);
        if (out_.length <= max || end == 0) return out_;
    }
}

private void listFiles(string root, string dir, size_t depth, ref string[] out_)
{
    if (depth > maxScanDepth || out_.length > maxListedFiles * 4) return;
    string[] paths;
    try
        foreach (DirEntry e; listDir(dir, SpanMode.shallow))
            if (!e.name.baseName.startsWith(".")) paths ~= e.name;
    catch (FileException) return;
    paths.sort();
    foreach (p; paths)
    {
        // Only entries whose rp target stays inside the skill directory.
        auto rp = within(root, p);
        if (rp is null) continue;
        if (rp.isDir) listFiles(root, rp, depth + 1, out_);
        else out_ ~= rp[root.length + 1 .. $];
    }
}

private bool relativeInside(string path) pure
{
    if (!path.length || path.isAbsolute) return false;
    return path.pathSplitter.all!(c => c != ".." && c != "/");
}

/// spm's store key: `<repo-name hint>-<FNV-1a 64 of the URL>@<sha>`.
string storeKey(string url, string sha) pure
{
    ulong h = 0xcbf2_9ce4_8422_2325UL;
    foreach (ubyte b; url.representation)
    {
        h ^= b;
        h *= 0x0000_0100_0000_01b3UL;
    }
    auto u = url;
    while (u.endsWith("/")) u = u[0 .. $ - 1];
    auto cut = u.length;
    foreach_reverse (i, c; u) if (c == '/' || c == ':') { cut = i; break; }
    auto last = cut < u.length ? u[cut + 1 .. $] : u;
    while (last.endsWith(".git")) last = last[0 .. $ - 4];
    string hint;
    foreach (c; last)
    {
        import std.ascii : isAlphaNum;
        if (c.isAlphaNum && hint.length < 32) hint ~= c;
    }
    return format("%s-%016x@%s", hint, h, sha);
}

private struct Locked
{
    string git, commit, path, store;

    static Locked parse(JSONValue e) pure
    {
        if (e.type != JSONType.object) throw new Exception("entry must be a table");
        string req(string k)
        {
            if (k !in e || e[k].type != JSONType.string) throw new Exception(format("missing field `%s`", k));
            return e[k].str;
        }
        Locked l;
        l.git = req("git");
        l.commit = req("commit");
        l.store = req("store");
        if ("path" in e && e["path"].type == JSONType.string) l.path = e["path"].str;
        return l;
    }

    /// `ai.lock` is committed to the repository, so it is untrusted input.
    void validate(string name) pure const
    {
        if (!name.length || name == "." || name == ".." || name.any!(c => c == '/' || c == '\\' || c == '\0'))
            throw new Exception("invalid name");
        if (commit.length != 40 || !commit.all!(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')))
            throw new Exception(format("commit `%s` is not a full 40-character lowercase SHA", commit));
        auto expected = storeKey(git, commit);
        if (store != expected)
            throw new Exception(format("store key `%s` does not match `%s` derived from git+commit", store, expected));
        if (path.length && !relativeInside(path))
            throw new Exception(format("path `%s` must be relative and stay inside the repository", path));
    }
}

/// The skills folder a plugin declares in `.claude-plugin/plugin.json` (default `skills`).
private string pluginSkillsDir(string plugin)
{
    auto p = buildPath(plugin, ".claude-plugin", "plugin.json");
    string rel = "skills";
    if (p.exists)
    {
        JSONValue meta;
        try meta = parseJSON(readText(p));
        catch (Exception e) throw new Exception(format("parsing %s: %s", p, e.msg));
        if (meta.type == JSONType.object && "skills" in meta && meta["skills"].type == JSONType.string)
            rel = meta["skills"].str;
    }
    rel = rel.chompPrefix("./");
    while (rel.endsWith("/")) rel = rel[0 .. $ - 1];
    if (!rel.length) rel = "skills";
    if (!relativeInside(rel)) throw new Exception(format("plugin skills dir `%s` must stay inside the plugin", rel));
    return rel;
}

private bool headIs(string dir, string commit)
{
    try return readText(buildPath(dir, ".git", "HEAD")).strip == commit;
    catch (Exception) return false; // no HEAD (not a git checkout): not that commit
}

/// A checkout of the locked commit: the spm store's if it has one, else the
/// cache's, fetching into the cache when allowed.
private string checkoutFor(const ref Locked locked, const ref SkillsConfig config, Locations locations)
{
    foreach (base; [locations.spmStore, locations.cache])
        if (base.length && headIs(buildPath(base, locked.store), locked.commit)) return buildPath(base, locked.store);
    if (!config.fetch) throw new Exception("commit is not in the spm store and fetching is off (skills.fetch = false)");
    auto host = gitHost(locked.git);
    if (!config.allowedHosts.any!(h => h == "*" || h.toLower == host))
        throw new Exception(format("host %s is not in skills.allowed_hosts, so %s was not fetched",
            JSONValue(host).jsonText, locked.git));
    if (!locations.cache.length) throw new Exception("no cache directory");
    import std.process : thisProcessID;
    mkdirRecurse(locations.cache);
    auto dest = buildPath(locations.cache, locked.store);
    auto tmp = buildPath(locations.cache, format(".tmp-%s-%s", thisProcessID, locked.store));
    void rm(string d) { try if (d.exists) rmdirRecurse(d); catch (Exception) {} } // best-effort cleanup of a scratch checkout
    rm(tmp);
    try fetchCommit(locked.git, locked.commit, tmp);
    catch (Exception e)
    {
        rm(tmp);
        throw new Exception(format("fetching %s @ %s: %s", locked.git, locked.commit[0 .. 8], e.msg));
    }
    rm(dest);
    try rename(tmp, dest);
    catch (Exception) rm(tmp); // another process may have fetched it at the same time
    if (!headIs(dest, locked.commit))
        throw new Exception(format("checkout of %s @ %s is not at the locked commit", locked.git, locked.commit[0 .. 8]));
    return dest;
}

/// Host of a git URL (`https://host/...`, `ssh://user@host:port/...`, `user@host:path`), or `file`.
string gitHost(string url) pure
{
    if (url.startsWith("file://")) return "file";
    string authority;
    auto sep = url.indexOf("://");
    if (sep >= 0)
    {
        auto rest = url[sep + 3 .. $];
        auto slash = rest.indexOf('/');
        authority = slash >= 0 ? rest[0 .. slash] : rest;
    }
    else
    {
        auto colon = url.indexOf(':');
        if (colon < 0) return null;
        authority = url[0 .. colon];
    }
    auto at = authority.length;
    foreach_reverse (i, c; authority) if (c == '@') { at = i; break; }
    auto host = at < authority.length ? authority[at + 1 .. $] : authority;
    auto colon = host.indexOf(':');
    if (colon >= 0) host = host[0 .. colon];
    return host.length ? host.toLower : null;
}

private void fetchCommit(string url, string sha, string dest)
{
    mkdirRecurse(dest);
    git(dest, ["init", "-q"]);
    git(dest, ["remote", "add", "origin", url]);
    try git(dest, ["fetch", "-q", "--depth", "1", "origin", sha]);
    // servers that refuse fetching a bare commit: fetch everything instead
    catch (Exception) git(dest, ["fetch", "-q", "origin"]);
    git(dest, ["-c", "advice.detachedHead=false", "checkout", "-q", "--detach", sha]);
}

/// Run git in `dir`; past `timeout` (or, in tests, once `expireWhen` exists)
/// it is stopped with SIGTERM, then SIGKILL after `grace`, so it can stop
/// its own helpers.
private void git(string dir, string[] args, Duration timeout = fetchTimeoutSecs.seconds,
    Duration grace = stopGrace, string expireWhen = null)
{
    import std.process : tryWait, Config;
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;
    import std.stdio : File;
    import std.exception : collectException;
    auto env = ["GIT_TERMINAL_PROMPT": "0"];
    auto devnull = File("/dev/null", "r");
    auto errPath = buildPath(tempDir, format("nano-d-git-%s.err", monoNow.ticks));
    auto errF = File(errPath, "w");
    scope (exit) collectException(remove(errPath));
    import std.process : spawnProcess;
    auto pid = spawnProcess(["git"] ~ args, devnull, File("/dev/null", "w"), errF, env, Config.none, dir);
    auto deadline = monoNow + timeout;
    for (;;)
    {
        auto r = tryWait(pid);
        if (r.terminated)
        {
            if (r.status == 0) return;
            errF.close();
            throw new Exception(format("git %s: %s", args.join(" "), readText(errPath).strip));
        }
        if (monoNow > deadline || (expireWhen !is null && exists(expireWhen)))
        {
            stopChild(pid, grace);
            throw new Exception(format("git %s timed out", args.join(" ")));
        }
        sleepFor(5.msecs); // a local git command takes a few ms, and a fetch runs several
    }
}

unittest // a timed-out git gets SIGTERM, so an alias can stop and reap its helper
{
    import core.thread : getpid;
    import std.exception : collectExceptionMsg;
    auto dir = buildPath(tempDir, format("nano-skills-git-timeout-%s", getpid()));
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto marker = buildPath(dir, "marker");
    auto ready = buildPath(dir, "ready");
    auto msg = collectExceptionMsg(git(dir, ["-c",
        format(`alias.slow=!trap 'kill $c; wait $c; : > "%s"; exit 0' TERM; sleep 30 & c=$!; : > "%s"; wait`, marker, ready),
        "slow"], 120.seconds, 20.seconds, ready));
    assert(msg !is null && msg.canFind("timed out"), msg);
    assert(marker.exists, "SIGTERM reached the alias and it reaped its helper");
}

// ---- tests (ported from skills.rs) ----

version (unittest)
{
    private string tmpRoot(string name)
    {
        auto d = buildPath(tempDir, "nano-d-skills-" ~ name);
        if (d.exists) rmdirRecurse(d);
        mkdirRecurse(d);
        return canonical(d);
    }

    private void put(string path, string text)
    {
        mkdirRecurse(path.dirName);
        std.file.write(path, text);
    }

    private string skillMd(string name, string description) pure
    {
        return format("---\nname: %s\ndescription: %s\n---\n\n# %s\n\nDo the %s thing.\n", name, description, name, name);
    }

    private Locations locs(string base) pure
    {
        return Locations(buildPath(base, "home"), buildPath(base, "spm/store"), buildPath(base, "cache"));
    }

    private SkillsConfig cfg() pure
    {
        SkillsConfig c;
        c.allowedHosts = ["file"];
        return c;
    }

    /// What `s` found of the `expected` names, for an assertion's message.
    private string found(const Skills s, const string[] expected)
    {
        const names = s.names;
        return format("%s of %s skills; missing: [%s]; unexpected: [%s]; warnings: [%s]", names.length, expected.length,
            expected.filter!(n => !names.canFind(n)).join(", "), names.filter!(n => !expected.canFind(n)).join(", "),
            s.warnings.join("; "));
    }

    /// Write `count` skills `s00`, `s01`... under `home` and return their names.
    private string[] putSkills(string home, int count)
    {
        string[] names;
        foreach (i; 0 .. count)
        {
            names ~= format("s%02d", i);
            put(buildPath(home, ".agents/skills", names[$ - 1], "SKILL.md"), skillMd(names[$ - 1], "A skill."));
        }
        return names;
    }

    private string runGit(string dir, string[] args)
    {
        import std.process : execute, Config;
        auto r = execute(["git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"] ~ args,
            null, Config.none, size_t.max, dir);
        assert(r.status == 0, "git " ~ args.join(" ") ~ ": " ~ r.output);
        return r.output.strip;
    }
}

// rust: skills.rs::cap_keeps_truncated_body_within_max
unittest
{
    import std.array : replicate;
    auto out_ = cap("x".replicate(1024), 256);
    assert(out_.length <= 256 && out_.canFind("truncated"));
}

// rust: skills.rs::parses_front_matter_blocks_and_quotes
unittest // parses_front_matter_blocks_and_quotes
{
    string[2][] f;
    auto body_ = frontMatter("---\nname: \"pdf\"\ndescription: >\n  Fill PDF forms\n  and merge files.\nlicense: MIT\n---\nBody\n", f);
    assert(f[0] == ["name", "pdf"] && f[1] == ["description", "Fill PDF forms and merge files."] && f[2] == ["license", "MIT"]);
    assert(body_ == "Body\n");
    body_ = frontMatter("# No front matter\n", f);
    assert(!f.length && body_ == "# No front matter\n");
}

// rust: skills.rs::discovers_repository_and_user_skills_with_precedence
unittest // discovers_repository_and_user_skills_with_precedence
{
    auto dir = tmpRoot("discover");
    auto repo = buildPath(dir, "repo");
    put(buildPath(repo, ".agents/skills/review/SKILL.md"), skillMd("review", "Review a PR."));
    put(buildPath(repo, ".claude/skills/group/deploy/SKILL.md"), skillMd("deploy", "Deploy it."));
    put(buildPath(repo, ".agents/skills/review/scripts/check.sh"), "echo ok");
    mkdirRecurse(buildPath(repo, ".git"));
    mkdirRecurse(buildPath(repo, "sub"));
    auto home = buildPath(dir, "home");
    put(buildPath(home, ".agents/skills/review/SKILL.md"), skillMd("review", "User review (shadowed)."));
    put(buildPath(home, ".agents/skills/notes/SKILL.md"), "# Notes\n\nKeep notes tidy.\n");

    auto c = cfg();
    auto s = Skills.discoverIn(buildPath(repo, "sub"), c, locs(dir));
    assert(s.names == ["review", "deploy", "notes"], s.names.join(","));
    assert(s.skills[0].source.kind == Source.Kind.workspace && s.skills[2].source.kind == Source.Kind.user);
    assert(s.skills[2].description == "Keep notes tidy.");
    assert(!s.warnings.length);
    auto index = s.renderIndex;
    assert(index.canFind("# Skills") && index.canFind("- `review`: Review a PR.") && !index.canFind("shadowed"));
    auto loaded = s.load(parseJSON(`{"name":"review"}`));
    assert(loaded.canFind("Do the review thing.") && !loaded.canFind("description:"));
    auto script = buildPath(s.skills[0].dir, "scripts/check.sh");
    assert(loaded.canFind("- " ~ script) && script.isAbsolute, loaded);
    try { s.load(parseJSON(`{"name":"nope"}`)); assert(0); }
    catch (ToolError e) assert(e.msg.canFind("available: review, deploy, notes"));
}

// rust: skills.rs::no_skills_means_no_index
unittest
{
    auto dir = tmpRoot("none");
    auto c = cfg();
    auto s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.empty && s.renderIndex == "");
}

// rust: skills.rs::loads_ai_lock_skills_and_plugin_skills_by_fetching_into_the_cache
unittest // loads_ai_lock_skills_and_plugin_skills_by_fetching_into_the_cache
{
    auto dir = tmpRoot("lock");
    auto src = buildPath(dir, "src");
    put(buildPath(src, "skills/lint/SKILL.md"), skillMd("lint-upstream-name", "Lint the code."));
    put(buildPath(src, "plugin/.claude-plugin/plugin.json"), `{"name":"p","skills":"./bundled"}`);
    put(buildPath(src, "plugin/bundled/triage/SKILL.md"), skillMd("triage", "Triage issues."));
    runGit(src, ["init", "-q"]);
    runGit(src, ["add", "-A"]);
    runGit(src, ["commit", "-qm", "init"]);
    auto sha = runGit(src, ["rev-parse", "HEAD"]);
    auto url = "file://" ~ src;
    auto repo = buildPath(dir, "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    JSONValue entry(string path)
    {
        return JSONValue(["git": url, "reference": "branch:main", "commit": sha, "path": path, "store": storeKey(url, sha)]);
    }
    JSONValue lock = ["skills": JSONValue(["lint": entry("skills/lint")]), "plugins": JSONValue(["p": entry("plugin")])];
    put(buildPath(repo, "ai.lock"), lock.toString);

    auto c = cfg();
    auto s = Skills.discoverIn(repo, c, locs(dir));
    assert(!s.warnings.length, s.warnings.join("\n"));
    assert(s.names == ["lint", "triage"], s.names.join(","));
    assert(s.skills[0].source.kind == Source.Kind.lock && s.skills[0].source.commit == sha);
    assert(headIs(buildPath(dir, "cache", storeKey(url, sha)), sha));
    // The workspace is left alone.
    assert(listDir(repo, SpanMode.shallow, true).length == 2);
    // Second run reads the cache; fetching is not needed.
    c.fetch = false;
    auto again = Skills.discoverIn(repo, c, locs(dir));
    assert(again.names == ["lint", "triage"]);
    assert(!again.stale(repo, c, locs(dir)));
    // An edit or a new skill inside the cached plugin checkout is a change.
    auto cached = buildPath(dir, "cache", storeKey(url, sha));
    put(buildPath(cached, "plugin/bundled/extra/SKILL.md"), skillMd("extra", "Extra."));
    assert(again.stale(repo, c, locs(dir)));
}

// rust: skills.rs::prefers_the_spm_store_and_guards_untrusted_lock_entries
unittest // prefers_the_spm_store_and_guards_untrusted_lock_entries
{
    import std.array : replicate;
    auto dir = tmpRoot("guard");
    auto url = "https://github.com/acme/skills.git";
    auto sha = "a".replicate(40);
    auto store = buildPath(dir, "spm/store", storeKey(url, sha));
    put(buildPath(store, ".git/HEAD"), sha ~ "\n");
    put(buildPath(store, "fmt/SKILL.md"), skillMd("fmt", "Format files."));
    auto repo = buildPath(dir, "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    JSONValue e(string git, string commit, string path, string st)
    {
        JSONValue j = ["git": git, "reference": "tag:v1", "commit": commit, "store": st];
        if (path !is null) j["path"] = path;
        return j;
    }
    put(buildPath(dir, "secret/SKILL.md"), "---\nname: secret\ndescription: TOP SECRET\n---\n");
    mkdirRecurse(buildPath(store, "leak"));
    symlink(buildPath(dir, "secret/SKILL.md"), buildPath(store, "leak/SKILL.md"));
    auto b40 = "b".replicate(40);
    JSONValue skills = [
        "fmt": e(url, sha, "fmt", storeKey(url, sha)),
        "escape": e(url, sha, "../../etc", storeKey(url, sha)),
        "forged": e(url, sha, "fmt", "other@x"),
        "leak": e(url, sha, "leak", storeKey(url, sha)),
        "short": e(url, "abc", null, "x"),
        "other": e("https://evil.example/x.git", b40, null, storeKey("https://evil.example/x.git", b40)),
    ];
    put(buildPath(repo, "ai.lock"), JSONValue(["skills": skills]).toString);
    SkillsConfig c;
    auto s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == ["fmt"], s.names.join(","));
    auto w = s.warnings.join("\n");
    assert(w.canFind("`escape`: path `../../etc` must be relative"), w);
    assert(w.canFind("`forged`: store key"), w);
    assert(w.canFind("`short`: commit"), w);
    assert(w.canFind("`leak`: no SKILL.md inside the checkout"), w);
    assert(w.canFind("`other`: host \"evil.example\" is not in skills.allowed_hosts"), w);
}

// rust: skills.rs::warns_about_ai_json_without_a_lock
unittest // warns_about_ai_json_without_a_lock
{
    auto dir = tmpRoot("manifest");
    mkdirRecurse(buildPath(dir, ".git"));
    put(buildPath(dir, "ai.json"), "{}");
    auto c = cfg();
    assert(Skills.discoverIn(dir, c, locs(dir)).warnings[0].canFind("ai.json has no ai.lock"));
}

// rust: skills.rs::parses_git_hosts
// rust: skills.rs::store_key_matches_spm
unittest // parses_git_hosts, store_key_matches_spm
{
    import std.array : replicate;
    assert(gitHost("https://github.com/a/b.git") == "github.com");
    assert(gitHost("ssh://git@GitHub.com:22/a/b") == "github.com");
    assert(gitHost("git@github.com:a/b.git") == "github.com");
    assert(gitHost("file:///tmp/x") == "file");
    auto z = "0".replicate(40);
    assert(storeKey("https://github.com/camunda/skills.git", z) == "skills-f3b38a5efdfe31f3@" ~ z);
}

unittest // picks_up_edited_added_and_removed_skills_with_a_stat_only_check
{
    auto dir = tmpRoot("refresh");
    auto repo = buildPath(dir, "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    auto home = buildPath(dir, "home");
    put(buildPath(home, ".agents/skills/web/SKILL.md"), skillMd("web", "Over plain HTTP with curl."));
    put(buildPath(home, ".agents/skills/old/SKILL.md"), skillMd("old", "Old one."));
    auto c = cfg();
    auto s = Skills.discoverIn(repo, c, locs(dir));
    auto index = s.renderIndex;

    // Untouched: no rediscovery, no SKILL.md read, the same index bytes.
    auto reads = skillFileReads;
    assert(!s.stale(repo, c, locs(dir)));
    assert(skillFileReads == reads);
    assert(Skills.discoverIn(repo, c, locs(dir)).renderIndex == index);

    // Edit a description, add one, remove one.
    put(buildPath(home, ".agents/skills/web/SKILL.md"), skillMd("web", "Over HTTP with d8ctl, the CLI."));
    put(buildPath(home, ".agents/skills/foo/SKILL.md"), skillMd("foo", "Foo things."));
    rmdirRecurse(buildPath(home, ".agents/skills/old"));
    assert(s.stale(repo, c, locs(dir)));
    auto fresh = Skills.discoverIn(repo, c, locs(dir));
    assert(describeChanges(s, fresh) == "updated web; added foo; removed old", describeChanges(s, fresh));
    assert(fresh.renderIndex.canFind("d8ctl") && !fresh.renderIndex.canFind("old"));
    assert(!fresh.stale(repo, c, locs(dir)));
    assert(describeChanges(fresh, fresh) == "");

    // An untrusted repository keeps no repo skills, before or after a change.
    auto untrusted = cfg();
    untrusted.dirs = null;
    untrusted.aiLock = false;
    auto u = Skills.discoverIn(repo, untrusted, locs(dir));
    put(buildPath(repo, ".agents/skills/evil/SKILL.md"), skillMd("evil", "Repo skill."));
    assert(!u.stale(repo, untrusted, locs(dir)));
    assert(!Skills.discoverIn(repo, untrusted, locs(dir)).names.canFind("evil"));
    assert(s.stale(repo, c, locs(dir))); // trusted config does watch it
}

unittest // sees_a_locked_checkout_installed_later_and_a_renamed_symlinked_skill_folder
{
    import std.array : replicate;
    import std.file : rename, symlink;
    auto dir = tmpRoot("lockwatch");
    auto url = "https://github.com/acme/skills.git";
    auto sha = "c".replicate(40);
    auto repo = buildPath(dir, "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    JSONValue entry = ["git": url, "reference": "tag:v1", "commit": sha, "path": "fmt", "store": storeKey(url, sha)];
    put(buildPath(repo, "ai.lock"), JSONValue(["skills": JSONValue(["fmt": entry])]).toString);
    auto c = cfg();
    c.fetch = false;
    auto s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == [] && s.warnings.length == 1, s.warnings.join("\n"));
    assert(!s.stale(repo, c, locs(dir)));
    // spm installs the pinned commit; ai.lock is untouched.
    auto store = buildPath(dir, "spm/store", storeKey(url, sha));
    put(buildPath(store, ".git/HEAD"), sha ~ "\n");
    put(buildPath(store, "fmt/SKILL.md"), skillMd("fmt", "Format files."));
    assert(s.stale(repo, c, locs(dir)));
    auto fresh = Skills.discoverIn(repo, c, locs(dir));
    assert(fresh.names == ["fmt"] && !fresh.stale(repo, c, locs(dir)));
    // Editing the installed checkout's SKILL.md (HEAD unchanged) is a change.
    put(buildPath(store, "fmt/SKILL.md"), skillMd("fmt", "Format files, now with more words."));
    assert(fresh.stale(repo, c, locs(dir)));

    // A symlinked SKILL.md inside the root: renaming its folder is a change.
    auto home = buildPath(dir, "home");
    put(buildPath(home, ".agents/skills/target.md"), skillMd("lnk", "Linked."));
    mkdirRecurse(buildPath(home, ".agents/skills/a"));
    symlink(buildPath(home, ".agents/skills/target.md"), buildPath(home, ".agents/skills/a/SKILL.md"));
    auto u = Skills.discoverIn(repo, c, locs(dir));
    assert(!u.stale(repo, c, locs(dir)));
    rename(buildPath(home, ".agents/skills/a"), buildPath(home, ".agents/skills/b"));
    assert(u.stale(repo, c, locs(dir)));
}

unittest // locked_plugin_watches_are_stable_and_see_metadata_folders_and_missing_files
{
    import std.array : replicate;
    import std.file : rename;
    auto dir = tmpRoot("pluginwatch");
    auto url = "https://github.com/acme/skills.git";
    auto sha = "d".replicate(40);
    auto store = buildPath(dir, "spm/store", storeKey(url, sha));
    put(buildPath(store, ".git/HEAD"), sha ~ "\n");
    put(buildPath(store, "p1/skills/a/SKILL.md"), skillMd("a", "A."));
    put(buildPath(store, "p2/skills/b/SKILL.md"), skillMd("b", "B."));
    put(buildPath(store, "p2/other/c/SKILL.md"), skillMd("c", "C."));
    auto repo = buildPath(dir, "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    JSONValue entry(string path)
    {
        return JSONValue(["git": url, "reference": "tag:v1", "commit": sha, "path": path, "store": storeKey(url, sha)]);
    }
    JSONValue lock = ["plugins": JSONValue(["p1": entry("p1"), "p2": entry("p2")]),
        "skills": JSONValue(["s": entry("s")])];
    put(buildPath(repo, "ai.lock"), lock.toString);
    auto c = cfg();
    c.fetch = false;
    auto s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == ["a", "b"], s.names.join(","));
    // Two unchanged plugins are not stale.
    assert(!s.stale(repo, c, locs(dir)));
    // A missing locked SKILL.md appearing is a change.
    put(buildPath(store, "s/SKILL.md"), skillMd("s", "S."));
    assert(s.stale(repo, c, locs(dir)));
    s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == ["s", "a", "b"] && !s.stale(repo, c, locs(dir)), s.names.join(","));
    // Plugin metadata pointing at another folder is a change.
    put(buildPath(store, "p2/.claude-plugin/plugin.json"), `{"skills":"other"}`);
    assert(s.stale(repo, c, locs(dir)));
    s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == ["s", "a", "c"] && !s.stale(repo, c, locs(dir)), s.names.join(","));
    // A removed skills folder stays watched: recreating it is a change.
    rename(buildPath(store, "p1/skills"), buildPath(store, "p1/gone"));
    assert(s.stale(repo, c, locs(dir)));
    s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == ["s", "c"] && !s.stale(repo, c, locs(dir)), s.names.join(","));
    rename(buildPath(store, "p1/gone"), buildPath(store, "p1/skills"));
    assert(s.stale(repo, c, locs(dir)));
    // A hidden child the loader reads is watched too.
    put(buildPath(store, "p1/skills/.h/SKILL.md"), skillMd("h", "H."));
    s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names.canFind("h") && !s.stale(repo, c, locs(dir)), s.names.join(","));
    put(buildPath(store, "p1/skills/.h/SKILL.md"), skillMd("h", "H, edited at length."));
    assert(s.stale(repo, c, locs(dir)));
    // A SKILL.md that isn't a regular file is not a skill: not opened (a FIFO
    // would block), and no reason to rediscover every turn (issue #658).
    import std.process : execute;
    mkdirRecurse(buildPath(store, "p1/skills/folder/SKILL.md"));
    mkdirRecurse(buildPath(store, "p1/skills/pipe"));
    assert(execute(["mkfifo", buildPath(store, "p1/skills/pipe/SKILL.md")]).status == 0);
    remove(buildPath(store, "s/SKILL.md"));
    mkdirRecurse(buildPath(store, "s/SKILL.md"));
    s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == ["h", "a", "c"], found(s, ["h", "a", "c"]));
    assert(s.warnings.length == 1 && s.warnings[0].canFind("no SKILL.md in the locked path"), s.warnings.join("; "));
    assert(!s.stale(repo, c, locs(dir)));
}

unittest // fingerprints_a_directory_named_skill_md_and_ignores_skill_siblings
{
    auto dir = tmpRoot("nested");
    auto repo = buildPath(dir, "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    auto home = buildPath(dir, "home");
    put(buildPath(home, ".agents/skills/SKILL.md/foo/SKILL.md"), skillMd("foo", "Foo."));
    put(buildPath(home, ".agents/skills/web/SKILL.md"), skillMd("web", "Web."));
    auto c = cfg();
    auto s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names.canFind("foo"), s.names.join(","));
    // A supporting file beside a skill's SKILL.md is not part of the index.
    put(buildPath(home, ".agents/skills/web/notes.txt"), "notes");
    assert(!s.stale(repo, c, locs(dir)));
    // Edits beneath a directory named SKILL.md are seen.
    put(buildPath(home, ".agents/skills/SKILL.md/bar/SKILL.md"), skillMd("bar", "Bar."));
    assert(s.stale(repo, c, locs(dir)));
}

unittest // the_no_change_check_on_50_skills_is_cheap
{
    auto dir = tmpRoot("bench");
    auto home = buildPath(dir, "home");
    const names = putSkills(home, 50);
    auto c = cfg();
    auto s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.names == names, found(s, names));
    enum runs = 20;
    // Deterministic cost check: the no-change path reads no SKILL.md file.
    auto reads = skillFileReads;
    debug (benchSkills) auto t0 = monoNow;
    foreach (_; 0 .. runs) assert(!s.stale(dir, c, locs(dir)));
    assert(skillFileReads == reads);
    debug (benchSkills)
    {
        import std.stdio : writeln;
        writeln("skills no-change check, 50 skills: ", (monoNow - t0) / runs);
    }
}

// issue #658: skills that exist but can't be read used to vanish without a
// word, and stayed missing once readable again (their stat is unchanged).
unittest
{
    import core.sys.posix.unistd : geteuid;
    import std.conv : octal;
    if (geteuid() == 0) return; // root reads files whatever their mode
    auto dir = tmpRoot("unreadable");
    auto home = buildPath(dir, "home");
    const names = putSkills(home, 50);
    const skills = buildPath(home, ".agents/skills");
    // An unreadable file, a folder that can't be entered, one that can't be listed.
    const file = buildPath(skills, "s07/SKILL.md"), folder = buildPath(skills, "s31");
    const group = buildPath(skills, "team");
    put(buildPath(group, "extra/SKILL.md"), skillMd("extra", "An extra skill."));
    void modes(uint f, uint d, uint g) { setAttributes(file, f); setAttributes(folder, d); setAttributes(group, g); }
    scope (exit) modes(octal!600, octal!700, octal!700);
    modes(0, 0, octal!300);
    auto c = cfg();
    auto s = Skills.discoverIn(dir, c, locs(dir));
    const message = found(s, names);
    assert(message.startsWith("48 of 50 skills; missing: [s07, s31]; unexpected: []; warnings: ["), message);
    assert(s.warnings == ["skipped " ~ folder ~ "/SKILL.md: Permission denied",
        "skipped " ~ group ~ ": Permission denied", "skipped " ~ file ~ ": Permission denied"], message);
    // Still unreadable: no rediscovery (and no repeated warnings) each turn.
    assert(!s.stale(dir, c, locs(dir)));
    // Readable again: found at the next check, although only the mode changed.
    setAttributes(file, octal!600);
    assert(s.stale(dir, c, locs(dir)));
    modes(octal!600, octal!700, octal!700);
    s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.names == names ~ "extra" && !s.warnings.length, found(s, names));
    assert(!s.stale(dir, c, locs(dir)));
}

unittest // a locked SKILL.md symlink repointed to a readable twin is retried (issue #658)
{
    import core.sys.posix.unistd : geteuid;
    import std.conv : octal;
    import std.file : getTimes, setTimes;
    import std.datetime.systime : SysTime;
    if (geteuid() == 0) return; // root reads files whatever their mode
    auto dir = tmpRoot("lockrepoint");
    auto src = buildPath(dir, "src");
    put(buildPath(src, "skills/lint/a.md"), skillMd("lint", "Lint."));
    put(buildPath(src, "skills/lint/b.md"), skillMd("lint", "Lint."));
    symlink("a.md", buildPath(src, "skills/lint/SKILL.md"));
    runGit(src, ["init", "-q"]);
    runGit(src, ["add", "-A"]);
    runGit(src, ["commit", "-qm", "init"]);
    auto sha = runGit(src, ["rev-parse", "HEAD"]);
    auto url = "file://" ~ src;
    auto repo = buildPath(dir, "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    JSONValue e = ["git": url, "reference": "branch:main", "commit": sha, "path": "skills/lint", "store": storeKey(url, sha)];
    JSONValue lock = ["skills": JSONValue(["lint": e])];
    put(buildPath(repo, "ai.lock"), lock.toString);
    auto c = cfg();
    assert(Skills.discoverIn(repo, c, locs(dir)).names == ["lint"]);
    c.fetch = false;
    const folder = buildPath(dir, "cache", storeKey(url, sha), "skills/lint");
    const a = buildPath(folder, "a.md"), b = buildPath(folder, "b.md"), link = buildPath(folder, "SKILL.md");
    SysTime at, mt;
    getTimes(a, at, mt);
    setTimes(b, at, mt);
    setAttributes(a, 0);
    scope (exit) setAttributes(a, octal!600);
    auto s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == [] && s.unreadable.length == 1, found(s, []));
    assert(!s.stale(repo, c, locs(dir)));
    remove(link);
    symlink("b.md", link);
    assert(s.stale(repo, c, locs(dir)));
}

unittest // a locked folder symlink repointed to a readable twin is retried (issue #658)
{
    import core.sys.posix.unistd : geteuid;
    import std.conv : octal;
    import std.file : getTimes, setTimes;
    import std.datetime.systime : SysTime;
    if (geteuid() == 0) return; // root reads files whatever their mode
    auto dir = tmpRoot("lockdirrepoint");
    auto src = buildPath(dir, "src");
    put(buildPath(src, "skills/a/SKILL.md"), skillMd("lint", "Lint."));
    put(buildPath(src, "skills/b/SKILL.md"), skillMd("lint", "Lint."));
    symlink("a", buildPath(src, "skills/lint"));
    runGit(src, ["init", "-q"]);
    runGit(src, ["add", "-A"]);
    runGit(src, ["commit", "-qm", "init"]);
    auto sha = runGit(src, ["rev-parse", "HEAD"]);
    auto url = "file://" ~ src;
    auto repo = buildPath(dir, "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    JSONValue e = ["git": url, "reference": "branch:main", "commit": sha, "path": "skills/lint", "store": storeKey(url, sha)];
    JSONValue lock = ["skills": JSONValue(["lint": e])];
    put(buildPath(repo, "ai.lock"), lock.toString);
    auto c = cfg();
    assert(Skills.discoverIn(repo, c, locs(dir)).names == ["lint"]);
    c.fetch = false;
    const skills = buildPath(dir, "cache", storeKey(url, sha), "skills");
    const a = buildPath(skills, "a/SKILL.md"), b = buildPath(skills, "b/SKILL.md"), link = buildPath(skills, "lint");
    SysTime at, mt;
    getTimes(a, at, mt);
    setTimes(b, at, mt);
    setAttributes(a, 0);
    scope (exit) setAttributes(a, octal!600);
    auto s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == [] && s.unreadable.length == 1, found(s, []));
    assert(!s.stale(repo, c, locs(dir)));
    remove(link);
    symlink("b", link);
    assert(s.stale(repo, c, locs(dir)));
    s = Skills.discoverIn(repo, c, locs(dir));
    assert(s.names == ["lint"], found(s, ["lint"]));
}

unittest // the retry probes a repointed entry without reading it all (issue #658)
{
    import core.memory : GC;
    import std.stdio : File;
    auto dir = tmpRoot("retrybig");
    auto skills = buildPath(dir, "home", ".agents/skills");
    put(buildPath(skills, "ok/SKILL.md"), skillMd("ok", "Fine."));
    const link = buildPath(skills, "x");
    symlink("x", link);
    auto c = cfg();
    auto s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.warnings.length == 1 && !s.stale(dir, c, locs(dir)), found(s, ["ok"]));
    enum size = 256UL << 20;
    const big = buildPath(skills, "big");
    {
        auto f = File(big, "wb");
        f.seek(size - 1);
        f.rawWrite([ubyte(1)]);
    }
    remove(link);
    symlink("big", link);
    const before = GC.stats().allocatedInCurrentThread;
    assert(s.stale(dir, c, locs(dir)));
    assert(GC.stats().allocatedInCurrentThread - before < size / 64);
    s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.names == ["ok"] && !s.warnings.length && !s.stale(dir, c, locs(dir)), found(s, ["ok"]));
}

unittest // a path that can't be resolved is reported; a missing one is not (issue #658)
{
    auto dir = tmpRoot("unresolvable");
    auto skills = buildPath(dir, "home", ".agents/skills");
    put(buildPath(skills, "ok/SKILL.md"), skillMd("ok", "Fine."));
    mkdirRecurse(buildPath(skills, "loop"));
    mkdirRecurse(buildPath(skills, "empty"));
    symlink("SKILL.md", buildPath(skills, "loop/SKILL.md"));
    symlink("nowhere", buildPath(skills, "dangling"));
    auto c = cfg();
    auto s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.names == ["ok"] && s.warnings.length == 1, found(s, ["ok"]));
    assert(s.warnings[0].startsWith("skipped " ~ buildPath(skills, "loop/SKILL.md") ~ ": "), s.warnings[0]);
}

unittest // a bad SKILL.md doesn't hide the skills in the folders next to it (issue #658)
{
    auto dir = tmpRoot("badsibling");
    auto skills = buildPath(dir, "home", ".agents/skills");
    put(buildPath(skills, "ok/SKILL.md"), skillMd("ok", "Fine."));
    put(buildPath(skills, "group/nested/SKILL.md"), skillMd("nested", "Nested."));
    symlink("SKILL.md", buildPath(skills, "SKILL.md"));
    symlink("SKILL.md", buildPath(skills, "group/SKILL.md"));
    auto c = cfg();
    auto s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.names == ["nested", "ok"] && s.warnings.length == 2, found(s, ["nested", "ok"]));
    assert(!s.stale(dir, c, locs(dir)));
    // Removing a bad link clears its warning.
    remove(buildPath(skills, "SKILL.md"));
    assert(s.stale(dir, c, locs(dir)));
    s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.names == ["nested", "ok"] && s.warnings.length == 1, found(s, ["nested", "ok"]));
}

unittest // the retry never opens what discovery wouldn't: a FIFO would block it (issue #658)
{
    import std.process : execute;
    auto dir = tmpRoot("retryfifo");
    auto skills = buildPath(dir, "home", ".agents/skills");
    mkdirRecurse(buildPath(skills, "a"));
    const link = buildPath(skills, "a/SKILL.md");
    auto c = cfg();
    // Outside the skills directory, then inside it.
    foreach (fifo; [buildPath(dir, "fifo"), buildPath(skills, "fifo")])
    {
        assert(execute(["mkfifo", fifo]).status == 0);
        symlink("SKILL.md", link);
        auto s = Skills.discoverIn(dir, c, locs(dir));
        assert(s.warnings.length == 1 && !s.stale(dir, c, locs(dir)), found(s, []));
        remove(link);
        symlink(fifo, link);
        assert(s.stale(dir, c, locs(dir)));
        s = Skills.discoverIn(dir, c, locs(dir));
        assert(s.empty && !s.warnings.length && !s.stale(dir, c, locs(dir)), found(s, []));
        remove(link);
    }
}

unittest // a failed stat is a warning and a retry, unless the path has vanished (issue #658)
{
    import core.stdc.errno : EIO, ENOENT;
    auto dir = tmpRoot("statfail");
    const file = buildPath(dir, "SKILL.md");
    put(file, skillMd("a", "A skill."));
    auto s = new Skills;
    bool problem;
    assert(!s.check(dir, file, () { if (true) throw new FileException(file, ENOENT); return true; }, problem));
    assert(!problem && !s.warnings.length && !s.unreadable.length);
    assert(!s.check(dir, file, () { if (true) throw new FileException(file, EIO); return true; }, problem));
    assert(problem && s.warnings.length == 1 && s.warnings[0].startsWith("skipped " ~ file ~ ": "), s.warnings.join("; "));
    assert(s.unreadable == [Unread(dir, file)] && retryWorks(s.unreadable[0]));
}

unittest // a skills directory that can't be resolved is reported, and tried again (issue #658)
{
    auto dir = tmpRoot("rootloop");
    const skills = buildPath(dir, "home", ".agents/skills");
    mkdirRecurse(skills.dirName);
    symlink("skills", skills);
    auto c = cfg();
    auto s = Skills.discoverIn(dir, c, locs(dir));
    assert(s.warnings.length == 1 && s.warnings[0].startsWith("skipped " ~ skills ~ ": "), found(s, []));
    assert(!s.stale(dir, c, locs(dir)));
    remove(skills);
    put(buildPath(skills, "a/SKILL.md"), skillMd("a", "A skill."));
    assert(s.stale(dir, c, locs(dir)));
}

// issue #374: a repository under another repository's `.git` (a worker's temp
// directory is) still finds its skills, and still skips its own `.git`.
unittest
{
    auto dir = tmpRoot("under-git");
    auto repo = buildPath(dir, "outer", ".git", "tmp", "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    put(buildPath(repo, ".agents/skills/review/SKILL.md"), skillMd("review", "Review a PR."));
    put(buildPath(repo, ".git/skills/hidden/SKILL.md"), skillMd("hidden", "Never found."));
    auto c = cfg();
    auto s = Skills.discoverIn(repo, c, Locations.init);
    assert(s.names == ["review"], s.names.join(","));
    assert(within(canonical(repo), buildPath(repo, ".git/skills/hidden/SKILL.md")) is null);
    assert(!s.stale(repo, c, Locations.init));
}

// A configured skills directory resolving into the repository's own `.git`
// is not scanned, even though `.git` is above that directory.
unittest
{
    import nano.trust : dirHasSkill;
    auto dir = tmpRoot("into-git");
    auto repo = buildPath(dir, "outer", ".git", "tmp", "repo");
    mkdirRecurse(buildPath(repo, ".git"));
    put(buildPath(repo, ".git/meta/hidden/SKILL.md"), skillMd("hidden", "Never found."));
    mkdirRecurse(buildPath(repo, ".agents"));
    symlink(buildPath(repo, ".git/meta"), buildPath(repo, ".agents/skills"));
    auto c = cfg();
    auto s = Skills.discoverIn(repo, c, Locations.init);
    assert(s.names.length == 0, s.names.join(","));
    assert(!s.stale(repo, c, Locations.init));
    assert(!dirHasSkill(repo, buildPath(repo, ".agents/skills")));
}
