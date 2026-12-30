/// The built-in destructive-command guard (port of `Guard` in
/// src/permissions.rs). It runs on every bash command regardless of the
/// user's rules and refuses operations whose damage would be catastrophic:
/// deleting `/`, home or system directories, writing raw devices, formatting
/// disks, force-pushing protected branches, dropping databases, and so on.
module nano.guard;

@safe:

import std.algorithm : canFind, any, filter, startsWith, endsWith, all;
import std.array : array;
import std.format : format;
import std.regex : regex, matchFirst, ctRegex, replaceAll;
import std.string : strip, toLower, indexOf;
import std.uni : asLowerCase;
import nano.shell;
import nano.option : Option, some, match;
import nano.result : orThrow;
import nano.cmdexpand;
import nano.paths;

immutable string[] dbClients = ["psql", "pgcli", "mysql", "mariadb", "mycli", "sqlite3", "litecli", "duckdb", "sqlcmd",
    "mongosh", "mongo", "redis-cli", "valkey-cli", "cqlsh", "clickhouse-client", "clickhouse", "cockroach", "snowsql",
    "usql", "bq"];

/// Directories whose contents are the operating system.
immutable string[] systemDirs = ["/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec", "/usr/share",
    "/etc", "/private/etc", "/System", "/boot", "/lib", "/lib32", "/lib64", "/proc", "/sys", "/dev", "/var/lib",
    "/private/var/lib", "/private/var/db"];

/// Exact `var` roots (descendants such as `/var/folders` are allowed).
immutable string[] varRoots = ["/var", "/private/var"];

private auto destructiveSql() nothrow
{
    static re = ctRegex!(`\b(drop\s+(database|schema|table|user|role|owned\s+by)\b|truncate\s+(table\s+)?[\w"` ~ "`"
        ~ `\[]|delete\s+from\s+[\w."` ~ "`" ~ `\[\]]+\s*($|;|'|"|\))|delete\s+from\s+[\w."` ~ "`"
        ~ `\[\]]+[^;]*\b(where|or)\s+(not\s+)?(true\b|\d+\s*=\s*\d+|'[^']*'\s*=\s*'[^']*'|"[^"]*"\s*=\s*"[^"]*")|alter\s+table\s+\S+\s+drop\s|dropDatabase\s*\(|flushall\b|flushdb\b)`,
        "i");
    return re;
}

private auto forkBomb()
{
    static re = ctRegex!(`:\s*\(\s*\)\s*\{[^}]*:\s*\|\s*:`);
    return re;
}

/// Refuse a redirection that writes directly to a raw device (`> /dev/sda`).
void deviceWriteAt(string target, string cwd)
{
    auto path = resolveTarget(target, cwd);
    bool dev = path.startsWith("/dev/") && !safeDevices.canFind(path) && !path.startsWith("/dev/fd/")
        && !path.startsWith("/dev/shm/") && !path.startsWith("/dev/pts/");
    if (dev) throw new Blocked(format("it writes directly to the device %s", target), destructiveHint);
}

/// Split arguments into flags and operands (everything after `--` is an operand).
void splitFlags(const Word[] args, out string[] flags, out const(Word)[] operands) pure nothrow
{
    bool onlyOperands = false;
    foreach (arg; args)
    {
        if (!onlyOperands && arg.text == "--") onlyOperands = true;
        else if (!onlyOperands && arg.text.startsWith("-") && arg.text.length > 1) flags ~= arg.text;
        else operands ~= arg;
    }
}

/// The `mv`/`cp` destination given via `-t DIR`, `-tDIR` or `--target-directory[=]DIR`.
Option!Word mvTargetDir(const Word[] args) pure
{
    enum attached = "--target-directory=";
    foreach (i, arg; args)
    {
        auto t = arg.text;
        if (t == "--") break;
        if (t.startsWith(attached)) return some(sliceWord(arg, attached.length));
        if (t == "--target-directory" || t == "-t")
            return i + 1 < args.length ? some(copyWord(args[i + 1])) : Option!Word.init;
        if (t.length > 2 && t.startsWith("-t") && !t.startsWith("--")) return some(sliceWord(arg, 2));
    }
    return Option!Word.init;
}

/// The checked-out branch in `dir`, or null.
string currentBranch(string dir)
{
    import std.process : execute, Config;
    try
    {
        auto r = execute(["git", "symbolic-ref", "--short", "-q", "HEAD"], null, Config.stderrPassThrough & Config.none,
            size_t.max, dir);
        auto name = r.output.strip;
        return r.status == 0 && name.length ? name : null;
    }
    catch (Exception) return null; // git missing or not a repository: no branch
}

/// A resolved path operand.
private struct Resolved
{
    string path;
    bool glob;
}

/// Result of `resolve`: undeterminable, empty (expands to nothing), or a path.
private enum Res { err, none, some }

/// One thing a path word may resolve to; `at` is set only for `Res.some`.
private struct Resolution
{
    Res kind;
    Resolved at;
    /// Its variables with several values were left undetermined.
    bool undetermined;
}

/// One text a word may expand to; `known` as in `Guard.substitute`.
private struct Expanded
{
    string text;
    bool known;
    /// `[start, end)` spans of `text` that came from unquoted expansions: the
    /// shell splits them into words and expands their globs.
    size_t[2][] open;

    /// Whether an unquoted expansion brought in a wildcard.
    bool globs() const pure => open.any!(s => text[s[0] .. s[1]].any!(c => "*?[".canFind(c)));

    /// Whether an unquoted expansion left text for the shell to split.
    bool splits() const pure nothrow => open.any!(s => s[1] > s[0]);

    /// Whether all text the shell may split is an ordinary path, without a
    /// character a line would plausibly put in `IFS`.
    bool plain() const pure
    {
        import std.ascii : isAlphaNum;
        return open.all!(s => text[s[0] .. s[1]].all!(c => c.isAlphaNum || c > 0x7F || "._-/~*?[]".canFind(c)));
    }

    /// The words the shell splits it into at `separators`; none when it is blank.
    string[] fields(string separators) const pure
    {
        string[] out_;
        size_t from;
        void end(size_t to) { if (to > from) out_ ~= text[from .. to]; }
        foreach (s; open)
            foreach (i; s[0] .. s[1])
                if (separators.canFind(text[i])) { end(i); from = i + 1; }
        end(text.length);
        return out_;
    }
}

unittest
{
    auto e = Expanded("a b c d", true, [[2, 5]]); // `"a "$x" d"` with x="b c"
    assert(e.fields(" ") == ["a b", "c d"] && !e.globs);
    assert(Expanded("a b", true).fields(" ") == ["a b"]);
    assert(Expanded(" ", true, [[0, 1]]).fields(" ") == []);
    assert(Expanded("a b/c-1.o", true, [[2, 9]]).plain && !Expanded("a b", true, [[0, 3]]).plain);
    assert(!Expanded("a:/etc", true, [[0, 6]]).plain);
    assert(Expanded("*/*", true, [[2, 3]]).globs && !Expanded("*/x", true, [[2, 3]]).globs);
}

/// One way the shell may expand a word and split it.
private struct Splitting
{
    Expanded whole;
    string[] fields;
}

private Blocked tooManyValues(const Word word) pure
{
    return new Blocked(format("the variables in `%s` may hold too many different values to check", word.text),
        "Use a literal path, or split the line into separate commands");
}

/// Most texts one word is checked for. A word whose variables may hold more
/// combinations of values is refused.
private enum maxExpansions = 256;

struct Guard
{
    /// Working directory, symlink-resolved.
    string cwd;
    string home;
    const(string)[] protectedBranches;
    Known[string] assigned;
    bool[string] loopBound;
    /// Directory relative paths resolve against; null once unknown.
    string base;
    size_t depth;
    /// Whether the OS write sandbox is on: it confines every write, so a
    /// redirect is not refused for the shape of its target (issue #617).
    bool sandboxed;
    /// Whether the line runs a builtin that may bind a variable without an
    /// assignment the dataflow sees (`read TMPDIR`): the inherited
    /// environment is then no evidence of a value (issue #617).
    bool envUntrusted;
    /// Whether a loop on the line runs a binding builtin or a nested script,
    /// or an expansion assigns a variable it computes (`${!ref:=/}`): every
    /// variable is then unknown to the guard (issue #617).
    bool varsUnknown;
    /// The variables whose values on the line are surely in force wherever it
    /// uses them (`settledVars`).
    bool[string] settled;
    /// The directory the flat readings of all the line's `cd`s lead to (see
    /// `flatReading`), tracked apart from `base`; null once unknown. Used only
    /// while `base` is unknown, to keep the refusals that rest on it:
    /// `detc=/dev; cd "$d"etc; echo y > sda`.
    string flatBase;

    void check(string raw, const Simple[] commands)
    {
        if (!matchFirst(raw, forkBomb()).empty) throw new Blocked("this looks like a fork bomb", destructiveHint);
        bool scanSql = false;
        foreach (cmd; commands)
        {
            foreach (r; cmd.redirects)
                if (writesFile(r)) deviceWrite(r.target);
            if (!cmd.words.length) continue;
            auto first = cmd.words[0];
            if (first.dynamic && !first.glob)
            {
                bool known;
                auto resolved = commandName(first, known);
                if (!known) throw new Blocked(format("`%s` runs a command computed at run time", first.text), programHint(first.text));
                if (resolved != first.text)
                {
                    if (depth >= maxExpandDepth) throw new Blocked("commands nest too deeply to inspect", simplifyHint);
                    auto line = resolved;
                    foreach (w; cmd.words[1 .. $]) line ~= " " ~ w.text;
                    Simple[] reparsed;
                    try reparsed = expandAll(parse(line).orThrow!(m => new Exception(m)));
                    catch (Blocked rule) throw rule; // keep the rule's own hint
                    catch (Exception e) throw new Blocked(format("could not inspect `%s` (%s)", line, e.msg), parseHint(e.msg));
                    ++depth;
                    scope (exit) --depth;
                    check(line, reparsed);
                    continue;
                }
            }
            auto program = basename(first.text);
            auto args = cmd.words[1 .. $];
            bool isInterp = interpreters.any!(p => program.startsWith(p));
            Word script;
            if (isInterp && interpreterInlineScript(args, script)) scriptText([script]);
            bool interpEval = isInterp && args.any!((a) {
                auto t = a.text;
                return ["-c", "-e", "-E", "-r", "--eval", "eval"].canFind(t)
                    || ((t.startsWith("-c") || t.startsWith("-e") || t.startsWith("-E") || t.startsWith("-r")) && t.length > 2)
                    || t.startsWith("--eval=");
            });
            scanSql |= cmd.words.any!(w => dbClients.canFind(basename(w.text))) || interpEval;
            switch (program)
            {
            case "cd", "pushd": changeDir(args); break;
            case "popd": base = flatBase = null; break;
            default: command(program, args);
            }
        }
        if (scanSql)
        {
            auto m = matchFirst(raw, destructiveSql());
            if (!m.empty) throw new Blocked(format("it runs destructive database statements (`%s`)", m.hit.strip), destructiveHint);
        }
    }

    /// The program a computed command name runs. Unlike a path it must read the
    /// same with and without its quotes: `u=un; "$u"set d` changes `d`, and what
    /// a resolved command does to variables isn't tracked (issue #668).
    private string commandName(const Word word, out bool known)
    {
        auto name = substitute(word, known).strip;
        foreach (flat; flatReading(word))
        {
            auto misread = expand(flat, null);
            known = known && misread.known && misread.text.strip == name;
        }
        return name;
    }

    void changeDir(const Word[] args)
    {
        ptrdiff_t ti = -1;
        foreach (i, a; args)
            if (!(a.text.startsWith("-") && a.text.length > 1 && !a.quoted)) { ti = i; break; }
        string next(bool flat)
        {
            string dir;
            if (ti < 0) dir = home;
            else if (args[ti].text == "-") dir = null;
            else dir = resolveDir(args[ti], flat);
            return dir !is null && isDir(dir) ? dir : null;
        }
        auto flatFrom = flatBase;
        flatBase = null; // no stand-in for `$PWD` in the directory itself
        auto actual = next(false);
        base = flatFrom;
        flatBase = next(true);
        base = actual;
    }

    /// The directory `word` names from `base`, or null when that isn't
    /// certain; with `flat`, the one its flat reading names. A wholly literal
    /// word (`cd '$d'`) has no other reading: when that directory is missing,
    /// the `cd` fails and `$d` says nothing about where the line goes on.
    private string resolveDir(const Word word, bool flat)
    {
        bool known = true;
        string text = word.text;
        if (word.dynamic)
        {
            text = substitute(word, known);
            if (flat) foreach (misread; flatReading(word))
            {
                auto e = expand(misread, null);
                text = e.text;
                known = e.known;
            }
        }
        if (!known || word.glob) return null;
        text = expandHome(text);
        if (text is null || base is null) return null;
        return resolveSymlinks(joinPath(base, text));
    }

    string expandHome(string text) pure
    {
        if (text == "~" || text.startsWith("~/"))
        {
            if (home is null) return null;
            return home ~ text[1 .. $];
        }
        return text;
    }

    void command(string program, const Word[] args)
    {
        bool has(string flag) { return args.any!(a => a.text == flag); }
        bool anyWord(const string[] names) { return args.any!(a => names.canFind(a.text)); }
        string[] flags;
        const(Word)[] targets;
        switch (program)
        {
        case "rm":
            splitFlags(args, flags, targets);
            bool recursive = flags.any!(f => f == "--recursive" || (!f.startsWith("--") && (f.canFind('r') || f.canFind('R'))));
            if (flags.canFind("--no-preserve-root"))
                throw new Blocked("`rm --no-preserve-root` can delete the whole filesystem", destructiveHint);
            if (recursive) foreach (t; targets) protect(t, true, "rm -r");
            break;
        case "mv":
            splitFlags(args, flags, targets);
            const(Word)[] sources = targets;
            auto dest = mvTargetDir(args).match!((Word dir) {
                if (!dir.glob) return [dir];
                // The path as text too, as `resolve` does for a value: the
                // wildcard's parent hides what follows the wildcard.
                auto written = copyWord(dir);
                written.glob = false;
                return [dir, written];
            }, () {
                if (!targets.length) return null;
                sources = targets[0 .. $ - 1];
                return [copyWord(targets[$ - 1])];
            });
            foreach (source; sources) protect(source, true, "mv");
            foreach (dir; dest)
                foreach (d; followSymlink(dir)) protect(d, false, "mv");
            break;
        case "chmod", "chown", "chgrp":
            splitFlags(args, flags, targets);
            bool recursive = flags.any!(f => f == "--recursive" || (!f.startsWith("--") && f.canFind('R')));
            if (recursive)
            {
                size_t skip = flags.any!(f => f.startsWith("--reference")) ? 0 : 1;
                foreach (i, t; targets)
                    if (i >= skip) protect(t, false, program);
            }
            break;
        case "find":
            if (has("-delete")) findDelete(args, anyWord(["-name", "-iname", "-path", "-ipath", "-regex", "-iregex",
                "-wholename"]));
            break;
        case "dd":
            foreach (a; args)
                if (a.text.startsWith("of=")) deviceOperand(a, "of=");
            break;
        case "shred", "blkdiscard":
            splitFlags(args, flags, targets);
            foreach (t; targets) deviceOperand(t);
            break;
        case "mke2fs", "mkswap", "wipefs", "fdisk", "sfdisk", "gdisk", "sgdisk", "cfdisk", "parted":
            throw new Blocked(format("`%s` rewrites disk partitions or filesystems", program), destructiveHint);
        case "diskutil":
            bool destructive = args.any!((a) {
                auto t = a.text.toLower;
                return t.startsWith("erase") || ["zerodisk", "randomdisk", "secureerase", "partitiondisk", "reformat",
                    "deletevolume", "deletecontainer", "splitpartition", "mergepartitions"].canFind(t);
            });
            if (destructive) throw new Blocked("`diskutil` would erase or repartition a disk", destructiveHint);
            break;
        case "shutdown", "reboot", "halt", "poweroff":
            throw new Blocked(format("`%s` stops the machine", program), destructiveHint);
        case "dropdb", "dropuser":
            throw new Blocked(format("`%s` deletes a database or role", program), destructiveHint);
        case "git":
            git(args);
            break;
        default:
            if (program.startsWith("mkfs") || program.startsWith("newfs"))
                throw new Blocked(format("`%s` formats a disk", program), destructiveHint);
            if (program == "mysqladmin" && has("drop")) throw new Blocked("`mysqladmin drop` deletes a database", destructiveHint);
            if ((program == "terraform" || program == "tofu") && (has("destroy") || (has("apply") && has("-destroy"))))
                throw new Blocked("it destroys infrastructure", destructiveHint);
            if (program == "pulumi" && has("destroy")) throw new Blocked("it destroys infrastructure", destructiveHint);
            if ((program == "kubectl" || program == "oc") && has("delete")
                && (anyWord(["namespace", "namespaces", "ns", "--all", "--all-namespaces", "-A"])
                    || args.any!(a => a.text.startsWith("ns/") || a.text.startsWith("namespace/")
                        || a.text.startsWith("namespaces/"))))
                throw new Blocked("it deletes Kubernetes namespaces or every resource of a kind", destructiveHint);
            if (program == "aws" && has("s3") && (has("rb") || (has("rm") && has("--recursive"))))
                throw new Blocked("it deletes S3 buckets or their contents", destructiveHint);
            string[] words = [program];
            foreach (a; args) words ~= a.text;
            bool contains(string w) { return words.canFind(w); }
            bool migrateReset = false;
            foreach (i; 1 .. words.length)
                if (words[i - 1] == "migrate" && words[i] == "reset") migrateReset = true;
            bool prisma = contains("prisma") && (migrateReset || contains("--force-reset") || contains("--accept-data-loss"));
            bool rails = ["rails", "rake", "bundle", "npm", "pnpm", "yarn", "bun"].canFind(program)
                && (contains("db:drop") || contains("db:reset") || contains("db:purge"));
            bool django = words.any!(w => basename(w) == "manage.py") && (contains("flush") || contains("reset_db"));
            if (prisma || rails || django) throw new Blocked("it drops or resets a database", destructiveHint);
        }
    }

    private void findDelete(const Word[] args, bool narrowed)
    {
        bool follow = false;
        size_t s = 0;
        while (s < args.length)
        {
            auto t = args[s].text;
            if (t == "-H" || t == "-L") { follow = true; ++s; }
            else if (t == "-P") { follow = false; ++s; }
            else if (t == "-D") s += 2;
            else if (t.startsWith("-O")) ++s;
            else break;
        }
        if (s > args.length) s = args.length;
        Word[] starts;
        // Every start path may expand to nothing. Asked of each operand as
        // written: `followSymlink` splits one into its alternatives.
        bool mayVanish = true;
        foreach (a; args[s .. $])
        {
            if (a.text.startsWith("-") || a.text == "(" || a.text == "!") break;
            if (!resolve(a).any!(r => r.kind == Res.none)) mayVanish = false;
            starts ~= follow ? followSymlink(a) : [copyWord(a)];
        }
        Word implicit;
        implicit.text = ".";
        Word[] kept;
        foreach (w; starts)
            if (resolve(w).any!(r => r.kind != Res.none)) kept ~= w;
        if (mayVanish) kept ~= follow ? followSymlink(implicit) : [implicit];
        if (narrowed)
        {
            foreach (st; kept)
            {
                if (resolve(st).any!(r => r.kind == Res.err))
                    throw loopBlocked(format("`find -delete` start path `%s` expands a loop variable whose value cannot be "
                        ~ "determined", st.text));
            }
            foreach (st; kept)
                foreach (r; resolve(st))
                {
                    if (r.kind != Res.some) continue;
                    auto what = catastrophicRoot(r.at.path);
                    if (what !is null)
                        throw new Blocked(format("`find -delete` under %s (%s) can remove protected files", what,
                            r.at.path), destructiveHint);
                }
            if (findPredicateReachesGit(args))
                foreach (st; kept)
                    foreach (r; resolve(st))
                        if (r.kind == Res.some && containsGitDir(r.at.path))
                            throw new Blocked(format("`find -delete` under %s can recurse into a git repository's .git "
                                ~ "directory", r.at.path), destructiveHint);
        }
        else
            foreach (st; kept) protect(st, true, "find -delete");
    }

    /// Refuse a write to a device. Without the sandbox a target nano-coder
    /// can't resolve (a variable it can't determine, a substitution) is
    /// refused too; with it, the sandbox confines the write (issue #617).
    void deviceWrite(const Word target)
    {
        immutable loose = looseWrite(target);
        // As one word: `sh` may not split a redirect target.
        foreach (e; expansions(target)) deviceWriteTo(target.text, e, loose);
        if (sandboxed && separatorsUnknown) return;
        // `bash` splits it, which drops blanks around a path. Several words
        // are an error there, so only a single one names a file.
        foreach (way; splittings(target))
            if (way.fields.length == 1) deviceWriteTo(target.text, Expanded(way.fields[0], way.whole.known), loose);
    }

    /// `deviceWrite` for an operand, which the shell may split into several:
    /// each one that starts with `prefix` names a target after it.
    private void deviceOperand(const Word word, string prefix = null)
    {
        auto target = word.text[prefix.length .. $];
        immutable loose = looseWrite(prefix.length ? sliceWord(word, prefix.length) : word);
        foreach (way; splittings(word))
        {
            // Judged before the split: a computed text may leave no words.
            if (!way.whole.known) deviceWriteTo(target, way.whole, loose);
            else foreach (field; way.fields)
                if (field.startsWith(prefix)) deviceWriteTo(target, Expanded(field[prefix.length .. $], true), loose);
        }
    }

    /// Whether `target` is a path like `"$d"etc` or `'a$b'` that is written
    /// without the sandbox: every path it may name must then be harmless, not
    /// only no device. Unless its values are certain, its flat text, which
    /// reads a variable that isn't there (`$detc`), is checked here as well: it
    /// must name no device and, without the sandbox, be known. That refuses a
    /// `$d` that may be unset.
    private bool looseWrite(const Word target)
    {
        bool loose = false;
        foreach (flat; flatReading(target))
        {
            loose = !sandboxed;
            // With the sandbox an unknown (empty) value goes unchecked below.
            if (exact(target) && (!sandboxed || expansions(target).all!(e => e.known))) continue;
            // Without a choice: one with several values is not known.
            deviceWriteTo(target.text, expand(flat, null));
            if (!sandboxed) foreach (e; expansions(flat)) deviceWriteTo(target.text, e);
        }
        return loose;
    }

    /// `word` as its text alone reads when that differs from what the shell
    /// does: `"$d"etc` as `$detc`, and `'$d'` as an expansion.
    private static Option!Word flatReading(const Word word) pure
    {
        import std.ascii : isAlphaNum;
        immutable differs = word.literalDollars.length || word.expansionSpans.any!(span => span[1] < word.text.length
            && (word.text[span[1]].isAlphaNum || word.text[span[1]] == '_'));
        if (!differs) return Option!Word.init;
        auto flat = copyWord(word);
        flat.quotedDollars ~= flat.literalDollars; // a value is not split here
        flat.literalDollars = null;
        flat.expansionSpans = null;
        flat.dynamic = true;
        return some(flat);
    }

    /// Whether the texts `word` may expand to are known, surely in force and
    /// the very paths it names: the shell expands no wildcard and splits
    /// nothing in them.
    private bool exact(const Word word) const pure
    {
        if (word.glob || word.text.canFind('`')) return false;
        if (!word.expansionDollars.length) return true;
        return !varsUnknown && !envUntrusted && word.expansionDollars.all!((at) {
            auto rest = word.text[at + 1 .. $];
            immutable close = rest.indexOf('}');
            auto name = !rest.startsWith("{") ? bareName(word, at, null) : close > 0 ? rest[1 .. close] : null;
            if (name !in settled || name in loopBound) return false;
            auto a = name in assigned;
            if (a is null || !a.values.length || a.computed || a.truncated) return false;
            return word.quotedDollars.canFind(at) || ("IFS" !in assigned
                && a.values.all!(v => !v.any!(c => (defaultIfs ~ "*?[").canFind(c))));
        });
    }

    /// `deviceWrite` for one text `target` may expand to. With `loose` it must
    /// not name a dangerous path either.
    private void deviceWriteTo(string target, Expanded expanded, bool loose = false)
    {
        auto t = expanded.text;
        if (!expanded.known)
        {
            if (sandboxed) return;
            throw new Blocked(format("it redirects to `%s`, a target computed at run time", target), redirectHint(target));
        }
        string b;
        if (expandTilde(t).isAbsolute) b = cwd;
        else
        {
            if (base is null)
            {
                if (sandboxed)
                {
                    if (flatBase !is null) deviceWriteAt(t, flatBase);
                    return;
                }
                throw new Blocked(format("it redirects to `%s`, relative to a directory nano-coder can't determine", target), redirectHint(target));
            }
            b = base;
        }
        deviceWriteAt(t, b);
        if (!loose) return;
        auto path = resolveTarget(t, b);
        auto what = danger(path, false);
        if (what !is null)
            throw new Blocked(format("it writes to `%s`, which is %s (%s)", target, what, path),
                "Write inside the workspace, or name the path without a variable or a quoted `$`");
    }

    /// Refuse to delete, move or recursively re-permission a catastrophic path.
    void protect(const Word word, bool protectCwd, string action)
    {
        foreach (r; resolve(word)) protectOne(word, r, protectCwd, action);
    }

    /// `protect` for one path `word` may resolve to.
    private void protectOne(const Word word, Resolution found, bool protectCwd, string action)
    {
        auto r = found.at;
        final switch (found.kind)
        {
        case Res.none: return;
        case Res.err:
            if (word.dynamic && referencesVars(word, loopBound))
                throw loopBlocked(format("cannot allow a loop: `%s %s` depends on a loop variable whose value nano-coder "
                    ~ "cannot determine after the loop (the shell leaves it holding the last iterated value)",
                    action, word.text));
            if (word.dynamic && varsUnknown && word.text.canFind('$'))
                throw new Blocked(format("`%s %s` depends on a variable, and a loop, child-process script or "
                    ~ "`${...}` expansion on this line may rebind variables, so nano-coder can't determine the path", action,
                    word.text), "Use a literal path, or move the loop or expansion to its own command");
            if (word.dynamic && envUntrusted && referencesInherited(word))
                throw new Blocked(format("`%s %s` depends on a variable the line may rebind with a builtin "
                    ~ "(`read`, `printf -v`, ...), so nano-coder can't determine the path", action, word.text),
                    "Assign the variable a literal value on this line, or use a literal path");
            throw new Blocked(format("`%s %s` runs after a `cd` to a directory nano-coder can't determine", action,
                word.text), "Use an absolute path instead of one relative to the `cd`");
        case Res.some:
            auto what = danger(r.path, protectCwd);
            if (what !is null)
                throw new Blocked(format("`%s %s` would affect %s (%s%s)", action, word.text, what, r.path, r.glob ? "/*" : ""), destructiveHint);
        }
    }

    /// Why deleting/moving/re-permissioning `p` would be catastrophic, or null.
    string danger(string p, bool protectCwd) pure
    {
        if (samePath(p, "/")) return "the filesystem root";
        if (protectCwd && samePath(p, cwd)) return "the working directory";
        if (protectCwd && startsWithPath(cwd, p)) return "a parent of the working directory";
        if (home !is null)
        {
            if (startsWithPath(home, p)) return "your home directory";
            auto par = parent(p);
            if (par !is null && samePath(par, home))
            {
                auto name = fileName(p);
                if (name is null) return null;
                return format("a top-level folder of your home directory (~/%s)", name);
            }
        }
        bool rootWorkspace = samePath(cwd, "/");
        bool inWorkspace = !rootWorkspace && startsWithPath(p, cwd) && !samePath(p, cwd);
        if (!inWorkspace && componentCount(p) <= 2) return "a top-level system directory";
        if (!inWorkspace && systemDirs.any!(d => startsWithPath(p, d))) return "a system directory";
        if (!inWorkspace && varRoots.canFind(p)) return "a system directory";
        if (inGitDir(p)) return "a git repository's .git directory";
        return null;
    }

    /// Whether `p` passes through a `.git` directory. Inside the workspace only
    /// the part below the working directory counts: a workspace that itself
    /// sits under some `.git` (a worker's temp directory does, issue #374)
    /// still guards its own repositories' `.git`, but is not wholly off limits.
    bool inGitDir(string p) pure
    {
        auto parts = components(p);
        if (!samePath(cwd, "/") && startsWithPath(p, cwd) && !cwdIsGitMetadata())
            parts = parts[components(cwd).length .. $];
        return parts.canFind(".git");
    }

    /// Whether the working directory is itself git metadata: a `.git`
    /// directory, or anything below it other than a scratch directory
    /// (`.git/tmp`, `.git/nano-tmp`: worker workspaces and test temp dirs). The check is an allowlist so any
    /// unknown git state dir (rebase-merge, sequencer, ...) stays guarded.
    bool cwdIsGitMetadata() pure
    {
        static immutable scratchDirs = ["tmp", "nano-tmp"];
        auto parts = components(cwd);
        foreach_reverse (i, part; parts)
        {
            if (part != ".git") continue;
            return i + 1 == parts.length || !scratchDirs.canFind(parts[i + 1]);
        }
        return false;
    }

    /// Like `danger`, but only catastrophic roots outside the workspace.
    string catastrophicRoot(string p) pure
    {
        if (inGitDir(p)) return "a git repository's .git directory";
        if (!samePath(cwd, "/") && startsWithPath(p, cwd)) return null;
        if (samePath(p, "/")) return "the filesystem root";
        if (home !is null)
        {
            if (startsWithPath(home, p)) return "your home directory";
            auto par = parent(p);
            if (par !is null && samePath(par, home)) return "a top-level folder of your home directory";
        }
        if (componentCount(p) <= 1) return "a top-level system directory";
        if (systemDirs.any!(d => startsWithPath(p, d))) return "a system directory";
        if (varRoots.canFind(p)) return "a system directory";
        return null;
    }

    /// Follow a command-line symlink operand to its real path: the real path
    /// of every symlink `word` may name, and `word` itself when it may name
    /// something else.
    Word[] followSymlink(const Word word)
    {
        Word[] out_;
        bool other;
        foreach (r; resolve(word))
        {
            auto canon = r.kind == Res.some && !r.at.glob && isSymlink(r.at.path) ? canonicalize(r.at.path) : null;
            if (canon !is null) out_ ~= Word(canon);
            // Not as the word itself: that would name the symlinks again.
            else if (r.undetermined && r.kind == Res.some && !r.at.glob) out_ ~= Word(r.at.path);
            else if (r.undetermined && r.kind == Res.none) continue; // names nothing
            else other = true;
        }
        if (other) out_ ~= copyWord(word);
        return out_;
    }

    /// Everything a path word may resolve to (never empty): one entry for each
    /// combination of values its variables may hold (issue #668), for each word
    /// an unquoted one splits into, and with those variables undetermined.
    private Resolution[] resolve(const Word word)
    {
        if (!word.dynamic) return [resolveText(word.text, word.glob)];
        // An inherited value a builtin may have rebound is unknown, not
        // empty: the path fails closed (issue #617).
        if (referencesVars(word, loopBound) || (varsUnknown && word.text.canFind('$'))
            || (envUntrusted && referencesInherited(word)))
            return [Resolution(Res.err)];
        Resolution[] out_;
        foreach (way; splittings(word))
        {
            if (!way.fields.length) out_ ~= Resolution(Res.none);
            // Scans the whole text: once, not per word.
            immutable globs = !word.glob && way.whole.globs;
            foreach (field; way.fields)
            {
                out_ ~= resolveText(field, word.glob);
                // A wildcard from a value adds the parent it empties. The path
                // as text stays checked: the parent alone would hide what
                // follows the wildcard (`build/*/../../.git`).
                if (globs) out_ ~= resolveText(field, true);
            }
        }
        // The values are checked on top of the path with such a variable
        // undetermined, never instead of it: an assignment in a child shell may
        // not reach this word, and `$d/..` is `/..` when `d` is then unset.
        const undetermined = undeterminedPick(word);
        if (undetermined.length)
        {
            auto r = resolveText(expand(word, undetermined).text, word.glob);
            r.undetermined = true;
            out_ ~= r;
        }
        // Likewise the flat text's path, unless the real one is certain: `find
        // "$d"etc -delete` is refused while `d` may be unset.
        if (!exact(word))
            foreach (flat; flatReading(word))
                foreach (r; resolve(flat))
                {
                    r.undetermined = true;
                    out_ ~= r;
                }
        return out_;
    }

    /// The `pick` for `expand` that leaves every variable of `word` with
    /// several literal values undetermined; empty when there is none.
    private size_t[string] undeterminedPick(const Word word)
    {
        size_t[string] pick;
        foreach (name; referencedVarNames(word))
            if (auto a = name in assigned)
                if (a.values.length > 1) pick[name] = a.values.length;
        return pick;
    }

    /// Whether the line gives `IFS` a value nano-coder can't determine.
    private bool separatorsUnknown() const pure
    {
        auto ifs = "IFS" in assigned;
        return ifs !is null && (ifs.computed || ifs.truncated);
    }

    /// Every way the shell may expand `word` and split it into words: each of
    /// its `expansions`, split at the default separators and at each value the
    /// line gives `IFS`. One value at a time: `IFS=/` splits `x:/etc` into
    /// harmless words that hide the `/etc` that `IFS=:` leaves. Throws
    /// `Blocked` when there are too many ways, or the separators aren't known
    /// and the text holds more than an ordinary path.
    private Splitting[] splittings(const Word word)
    {
        auto wholes = expansions(word);
        auto ifs = "IFS" in assigned;
        string[] separators = [defaultIfs];
        if (ifs !is null && wholes.any!(e => e.splits))
        {
            if (separatorsUnknown && !wholes.all!(e => e.plain))
                throw new Blocked(format("the shell splits `%s` at the characters in IFS, which nano-coder can't determine",
                    word.text), "Quote the variable, or set IFS to one literal value");
            separators ~= ifs.values.filter!(v => v != defaultIfs).array;
            if (wholes.length * separators.length > maxExpansions) throw tooManyValues(word);
        }
        Splitting[] out_;
        foreach (e; wholes)
            foreach (at; e.splits ? separators : separators[0 .. 1]) out_ ~= Splitting(e, e.fields(at));
        return out_;
    }

    /// Resolve one expansion `text` of a path word: `~` is expanded, and with
    /// `glob` a trailing all-wildcard component is a glob over its parent.
    private Resolution resolveText(string text, bool glob)
    {
        text = expandHome(text);
        if (text is null || !text.length) return Resolution(Res.none);
        string b = base;
        if (b is null)
        {
            if (text.startsWith("/")) b = "/";
            else return Resolution(Res.err);
        }
        auto raw = joinPath(b, text);
        auto path = text.endsWith("/") ? resolveSymlinks(raw) : resolveParent(raw);
        if (glob)
        {
            string[] prefix;
            foreach (part; components(text))
            {
                if (part.canFind('*') || part.canFind('?') || part.canFind('['))
                {
                    bool all_ = part.all!(c => c == '*' || c == '?' || c == '.');
                    auto par = resolveSymlinks(joinPath(b, fromComponents(prefix)));
                    return Resolution(Res.some, all_ ? Resolved(par, true) : Resolved(path, false));
                }
                prefix ~= part;
            }
        }
        return Resolution(Res.some, Resolved(path, false));
    }

    /// Whether `word` references a variable whose value would come from the
    /// inherited environment (not assigned on the line, not PWD or HOME). In
    /// `"$d"etc` the flat text's `$detc` counts as well as `$d`: a builtin may
    /// have rebound `d`, and this keeps such a word refused.
    bool referencesInherited(const Word word)
    {
        bool inherited(string name)
        {
            if (name == "PWD" || name == "HOME") return false;
            auto known = name in assigned;
            return known is null || known.elementsOnly;
        }
        return referencedVarNames(word).any!inherited || referencedVarNames(Word(word.text)).any!inherited;
    }

    /// Every text `word` may expand to: `substitute` for each combination of
    /// the values its variables may hold (issue #668). A variable that may
    /// also hold a computed value gets a placeholder as one of its values.
    /// Throws `Blocked` when there are too many combinations to check.
    private Expanded[] expansions(const Word word)
    {
        if (!word.dynamic) return [Expanded(word.text, true)];
        size_t[string][] picks = [null];
        bool[string] seen;
        if (!varsUnknown) foreach (name; referencedVarNames(word))
        {
            auto a = name in assigned;
            if (a is null || name in seen) continue;
            seen[name] = true;
            if (a.truncated) throw tooManyValues(word);
            immutable choices = a.values.length + (a.computed ? 1 : 0);
            if (choices < 2) continue; // `substitute` finds the only one itself
            if (picks.length * choices > maxExpansions) throw tooManyValues(word);
            size_t[string][] next;
            foreach (pick; picks)
                foreach (i; 0 .. choices)
                {
                    auto p = pick.dup;
                    p[name] = i;
                    next ~= p;
                }
            picks = next;
        }
        Expanded[] out_;
        foreach (pick; picks) out_ ~= expand(word, pick);
        return out_;
    }

    /// Substitute variables; `known` is false when a value is not known
    /// (unset ones become empty, as the shell would make them), or when the
    /// real value isn't certain and the flat text has an unknown one or reads
    /// differently: the shell may then use neither text.
    string substitute(const Word word, out bool known)
    {
        auto e = expand(word, null);
        known = e.known;
        if (known && !exact(word))
            foreach (flat; flatReading(word))
            {
                auto misread = expand(flat, null);
                known = misread.known && misread.text == e.text;
            }
        return e.text;
    }

    /// `substitute`, where `pick` chooses the value of a variable that may hold
    /// several, as an index into its `Known.values` (past the end: the computed
    /// one); without a choice such a variable is not known. A `$` the lexer
    /// found to be literal (`'$d'`) stays.
    private Expanded expand(const Word word, const size_t[string] pick)
    {
        import std.process : environment;
        static re = ctRegex!(`\$\{([A-Za-z_][A-Za-z0-9_]*)(:?[?\-=+][^}]*)?\}|\$([A-Za-z_][A-Za-z0-9_]*)|\$\([^)]*\)|\$\(\.\.\.\)`);
        auto text = word.text;
        bool k = !text.canFind('`'); // left only inside a `${...}`
        string replace(Captures)(Captures caps, string bare)
        {
            string name = caps[1].length ? caps[1] : bare;
            if (!name.length)
            {
                k = false;
                return "";
            }
            // A loop or child script may have rebound any name: no value is
            // trusted, for paths, directories and programs alike (issue #617).
            if (varsUnknown)
            {
                k = false;
                return "__" ~ name ~ "__";
            }
            string value;
            bool have = false;
            if (auto a = name in assigned)
            {
                auto chosen = name in pick;
                have = true;
                if (chosen !is null && *chosen < a.values.length) value = a.values[*chosen];
                else if (a.known) value = a.values[0];
                else { k = false; value = "__" ~ name ~ "__"; }
            }
            else if (name == "PWD")
            {
                // The flat directory only adds refusals: without the sandbox,
                // where a write to an unknown path is refused, it stays unknown.
                value = base !is null ? base : flatBase;
                have = value !is null;
                if (base is null && !sandboxed) k = false;
            }
            else if (name == "HOME") { if (home !is null) { value = home; have = true; } }
            else
            {
                value = envUntrusted ? null : envGet(name);
                have = value !is null;
            }
            if (have && !value.length) have = false;
            if (!have) k = false;
            string m = caps[2];
            string mm = m.startsWith(":") ? m[1 .. $] : m;
            if (have)
            {
                if (mm.startsWith("+")) return mm[1 .. $];
                return value;
            }
            if (mm.startsWith("?")) return "__" ~ name ~ "__";
            if (mm.startsWith("-") || mm.startsWith("=")) return mm[1 .. $];
            return "";
        }
        string out_;
        size_t[2][] open;
        size_t pos = 0; // up to here `text` is in `out_`
        size_t from = 0;
        while (true)
        {
            auto m = matchFirst(text[from .. $], re);
            if (m.empty) break;
            immutable start = from + m.pre.length;
            from = start + 1;
            if (word.literalDollars.canFind(start)) continue;
            // `"$d"etc` reads `$detc`: the lexer knows where the name ends.
            auto bare = m[3].length ? bareName(word, start, m[3]) : null;
            from = start + (bare.length ? 1 + bare.length : m.hit.length);
            out_ ~= text[pos .. start];
            immutable at = out_.length;
            out_ ~= replace(m, bare);
            if (!word.quotedDollars.canFind(start)) open ~= [at, out_.length];
            pos = from;
        }
        out_ ~= text[pos .. $];
        return Expanded(out_, k, open);
    }

    void git(const Word[] args)
    {
        string dir = base !is null ? base : flatBase !is null ? flatBase : cwd;
        size_t i = 0;
        while (i < args.length)
        {
            auto t = args[i].text;
            if (t == "-C")
            {
                if (i + 1 < args.length) dir = joinPath(dir, args[i + 1].text);
                i += 2;
            }
            else if (t == "-c" || t == "--git-dir" || t == "--work-tree" || t == "--namespace") i += 2;
            else if (t.startsWith("-")) ++i;
            else break;
        }
        if (i >= args.length || args[i].text != "push") return;
        bool force, delete_, all_;
        string[] positional;
        auto j = i + 1;
        while (j < args.length)
        {
            auto t = args[j].text;
            if (t == "--mirror") throw new Blocked("`git push --mirror` overwrites every ref on the remote", destructiveHint);
            else if (t == "--force" || t == "--force-if-includes") force = true;
            else if (t == "--delete") delete_ = true;
            else if (t == "--all" || t == "--branches") all_ = true;
            else if (["-o", "--push-option", "--repo", "--receive-pack", "--exec"].canFind(t)) ++j;
            else if (t.startsWith("--force-with-lease")) force = true;
            else if (t.startsWith("--")) {}
            else if (t.startsWith("-") && t.length > 1)
            {
                force |= t.canFind('f');
                delete_ |= t.canFind('d');
            }
            else positional ~= t;
            ++j;
        }
        static struct Target { string dst; bool plus; bool emptySrc; }
        Target[] targets;
        if (all_) foreach (b; protectedBranches) targets ~= Target(b, false, false);
        foreach (spec; positional.length > 1 ? positional[1 .. $] : [])
        {
            bool plus = spec.startsWith("+");
            while (spec.startsWith("+")) spec = spec[1 .. $];
            auto colon = spec.indexOf(':');
            string src = colon >= 0 ? spec[0 .. colon] : spec;
            string dst = colon >= 0 ? spec[colon + 1 .. $] : spec;
            if (!dst.length) dst = src;
            if (dst.canFind('*'))
            {
                foreach (b; protectedBranches) targets ~= Target(b, plus, !src.length);
                continue;
            }
            if (dst == "HEAD")
            {
                auto cur = currentBranch(dir);
                dst = cur is null ? "" : cur;
            }
            else
                while (dst.startsWith("refs/heads/")) dst = dst["refs/heads/".length .. $];
            targets ~= Target(dst, plus, !src.length);
        }
        if (!targets.length && (force || delete_))
        {
            auto cur = currentBranch(dir);
            if (cur is null)
                throw new Blocked("it force-pushes without naming a branch, and the current branch is unknown",
                    "Name the branch explicitly, e.g. `git push --force-with-lease origin my-branch`");
            targets ~= Target(cur, false, false);
        }
        foreach (t; targets)
        {
            if (!protectedBranches.canFind(t.dst)) continue;
            if (delete_ || t.emptySrc) throw new Blocked(format("it deletes the protected branch `%s` on the remote", t.dst), destructiveHint);
            if (force || t.plus) throw new Blocked(format("it force-pushes the protected branch `%s`", t.dst), destructiveHint);
        }
    }
}

private string envGet(string name)
{
    import std.process : environment;
    return environment.get(name);
}

// issue #374: a workspace that sits under some `.git` (a worker's temp
// directory does) is not wholly off limits, but `.git` below it still is,
// and any `.git` outside it too.
unittest
{
    Guard g;
    g.cwd = "/w/.git/tmp/ws";
    assert(g.danger("/w/.git/tmp/ws/build", true) is null);
    assert(g.danger("/w/.git/tmp/ws/repo/.git", true) == "a git repository's .git directory");
    assert(g.catastrophicRoot("/w/.git/tmp/ws/.git/refs") == "a git repository's .git directory");
    assert(g.catastrophicRoot("/w/.git/objects") == "a git repository's .git directory");
    assert(g.catastrophicRoot("/w/.git/tmp/ws/build") is null);
    // A cwd that is git metadata itself gets no exemption.
    g.cwd = "/repo/.git";
    assert(g.danger("/repo/.git/objects", true) == "a git repository's .git directory");
    assert(g.catastrophicRoot("/repo/.git/objects") == "a git repository's .git directory");
    g.cwd = "/repo/.git/refs";
    assert(g.danger("/repo/.git/refs/heads", true) == "a git repository's .git directory");
    assert(g.catastrophicRoot("/repo/.git/refs/heads") == "a git repository's .git directory");
    foreach (dir; ["rebase-merge", "rebase-apply", "sequencer", "svn", "subtree-cache"])
    {
        g.cwd = "/repo/.git/" ~ dir;
        assert(g.catastrophicRoot("/repo/.git/" ~ dir ~ "/x") == "a git repository's .git directory");
    }
    g.cwd = "/w/.git/nano-tmp/ws";
    assert(g.catastrophicRoot("/w/.git/nano-tmp/ws/build") is null);
    g.cwd = "/repo/.git/objects/ab";
    assert(g.catastrophicRoot("/repo/.git/objects/ab/cd") == "a git repository's .git directory");
}

// issue #617: with the environment untrusted (the line runs `printf`,
// `read`, ...), an inherited variable in a destructive path is unknown,
// not empty: the path fails closed instead of being skipped.
unittest
{
    import std.exception : assertThrown, assertNotThrown;
    Word w(string t) { Word r; r.text = t; r.dynamic = true; return r; }
    Guard g;
    g.cwd = "/w";
    g.base = "/w";
    g.envUntrusted = true;
    assertThrown!Blocked(g.protect(w("$NANO_GUARD_TEST_TARGET"), true, "rm -r"));
    assertThrown!Blocked(g.protect(w("${NANO_GUARD_TEST_TARGET}/x"), true, "rm -r"));
    g.assigned["T"] = Known(["/w/build"]);
    assertNotThrown!Blocked(g.protect(w("$T"), true, "rm -r"));
    g.envUntrusted = false;
    assertNotThrown!Blocked(g.protect(w("$NANO_GUARD_TEST_TARGET"), true, "rm -r"));
}
