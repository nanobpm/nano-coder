/// The built-in destructive-command guard (port of `Guard` in
/// src/permissions.rs). It runs on every bash command regardless of the
/// user's rules and refuses operations whose damage would be catastrophic:
/// deleting `/`, home or system directories, writing raw devices, formatting
/// disks, force-pushing protected branches, dropping databases, and so on.
module nano.guard;

@safe:

import std.algorithm : canFind, any, startsWith, endsWith, all;
import std.array : join;
import std.path : pathSplitter;
import std.format : format;
import std.regex : regex, matchFirst, ctRegex, replaceAll;
import std.string : strip, toLower, indexOf;
import std.process : environment;
import std.uni : asLowerCase;
import nano.shell;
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
    static bool device(string path)
    {
        return path !is null && path.startsWith("/dev/") && !safeDevices.canFind(path) && !path.startsWith("/dev/fd/")
            && !path.startsWith("/dev/shm/") && !path.startsWith("/dev/pts/");
    }
    // Also walk the unnormalized path the way the kernel does: `missing/..`
    // erased lexically would skip a symlink after it (issue #599).
    auto expanded = expandTilde(target);
    auto joined = expanded.isAbsolute ? expanded : joinPath(cwd, expanded);
    if (device(resolveTarget(target, cwd)) || device(resolveFully(joined))) throw new Blocked(format("it writes directly to the device %s", target), destructiveHint);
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
string mvTargetDir(const Word[] args) pure nothrow
{
    foreach (i, arg; args)
    {
        auto t = arg.text;
        if (t == "--") break;
        if (t.startsWith("--target-directory=")) return t["--target-directory=".length .. $];
        if (t == "--target-directory" || t == "-t") return i + 1 < args.length ? args[i + 1].text : null;
        if (t.length > 2 && t.startsWith("-t") && !t.startsWith("--")) return t[2 .. $];
    }
    return null;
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

/// Whether `raw` has a real subshell, command substitution or backtick:
/// a `(` or backtick outside quotes, or a `$(` or backtick inside double
/// quotes, or a pipeline or backgrounded command (both run in a subshell).
/// Quoted data such as `printf 'fn()'` is not shell syntax.
bool hasSubshellSyntax(string raw) pure nothrow @nogc
{
    static bool wordAt(string raw, size_t i, string w) pure nothrow @nogc
    {
        if (raw.length < i + w.length || raw[i .. i + w.length] != w) return false;
        if (raw.length == i + w.length) return true;
        auto d = raw[i + w.length];
        return d == ' ' || d == '\t' || d == '\n' || d == ';' || d == '&' || d == '|';
    }
    char quote = 0;
    // Whether `raw[i]` starts a word: only there does `#` open a comment
    // (`echo \ #x` has an escaped space, so its `#` is inside a word).
    bool wordStart = true;
    for (size_t i = 0; i < raw.length; i++)
    {
        auto c = raw[i];
        bool startsWord = wordStart;
        wordStart = quote == 0 && (c == ' ' || c == '\t' || c == '\n' || c == ';' || c == '&' || c == '|'
            || c == ')');
        if (quote == '\'') { if (c == '\'') quote = 0; continue; }
        if (c == '\\')
        {
            // A line continuation joins lines; it does not end a word.
            if (i + 1 < raw.length && raw[i + 1] == '\n') wordStart = startsWord;
            i++;
            continue;
        }
        if (quote == '"')
        {
            if (c == '"') quote = 0;
            else if (c == '`') return true;
            else if (c == '$')
            {
                // Line continuations vanish before parsing: `$\<newline>(` is `$(`.
                size_t j = i + 1;
                while (j + 1 < raw.length && raw[j] == '\\' && raw[j + 1] == '\n') j += 2;
                if (j < raw.length && raw[j] == '(') return true;
            }
            continue;
        }
        if (c == '<' && i + 1 < raw.length && raw[i + 1] == '<')
            return true; // a here-document body is not shell syntax this scan can read: fail closed
        if (c == '#' && startsWord)
        {
            // A comment runs to the end of the line; its apostrophes quote nothing.
            while (i + 1 < raw.length && raw[i + 1] != '\n') i++;
            continue;
        }
        if (c == '$' && i + 1 < raw.length && raw[i + 1] == '\'')
        {
            // ANSI-C quoting: a backslash escapes the next byte, `\'` included.
            for (i += 2; i < raw.length && raw[i] != '\''; i++)
                if (raw[i] == '\\') i++;
            continue;
        }
        if (c == '\'' || c == '"') quote = c;
        else if (c == '(' || c == '`') return true;
        else if (c == '|' && !(i + 1 < raw.length && raw[i + 1] == '|') && !(i > 0 && raw[i - 1] == '|'))
            return true; // each pipeline stage runs in its own subshell
        else if (c == '&' && !(i + 1 < raw.length && (raw[i + 1] == '&' || raw[i + 1] == '>'))
            && !(i > 0 && (raw[i - 1] == '&' || raw[i - 1] == '>' || raw[i - 1] == '<')))
            return true; // a backgrounded command runs in a subshell
    }
    return false;
}

unittest
{
    static Simple[] p(string s) { return parse(s).orThrow!(m => new Exception(m)); }
    assert(runsHiddenScope(p("'eval' 'cd b'")));
    assert(runsHiddenScope(p("eval>audit.log 'cd b'")));
    assert(runsHiddenScope(p("X=1 eval 'cd b'")));
    assert(runsHiddenScope(p("cd b; coproc cd /tmp")));
    assert(!runsHiddenScope(p("printf eval; echo coproc")));
    // Wrapper options don't hide the program they run.
    assert(runsHiddenScope(p("command -p eval 'cd b'")));
    assert(runsHiddenScope(p("command -- eval 'cd b'")));
    assert(runsHiddenScope(p("exec -- coproc cd /tmp")));
    assert(!runsHiddenScope(p("command -p printf eval")));
    // An assignment's value is not a program name.
    assert(!runsHiddenScope(p("LOG=/tmp/eval; cd build")));
    assert(!runsHiddenScope(p("X=/bin/coproc true")));
}

unittest
{
    assert(!hasSubshellSyntax("printf 'fn()' > out.txt"));
    assert(!hasSubshellSyntax(`echo "a (b)" 'it'"'"'s'`));
    assert(hasSubshellSyntax("(cd /tmp)"));
    assert(hasSubshellSyntax(`echo "$(id)"`));
    assert(hasSubshellSyntax("echo `id`"));
    assert(hasSubshellSyntax(`echo "x" (y)`));
    assert(!hasSubshellSyntax(`echo \(`));
    // An apostrophe in a comment or an escaped one in `$'…'` hides nothing.
    assert(hasSubshellSyntax("# don't\n(cd /tmp)"));
    assert(hasSubshellSyntax(`echo $'it\'s'; (cd /tmp)`));
    assert(!hasSubshellSyntax("echo a#b'c' # (x)"));
    // An escaped space keeps `#` in the word; a here-document fails closed.
    assert(hasSubshellSyntax("echo \\ #x; (cd /tmp)"));
    assert(hasSubshellSyntax("cat <<'EOF'\ndon't\nEOF\n(cd /tmp)"));
    assert(hasSubshellSyntax("cat <<EOF\nx\nEOF"));
    // A line continuation keeps the word boundary before a comment.
    assert(hasSubshellSyntax("cd b; \\\n# don't\n(cd /tmp)"));
    // Pipelines and background jobs run in subshells; `||`, `&&`, `2>&1` don't.
    assert(hasSubshellSyntax("true | cd /tmp"));
    assert(hasSubshellSyntax("cd /tmp & true"));
    assert(!hasSubshellSyntax("a || b && c 2>&1 &> f"));
}

/// Whether a parsed command runs `eval` or `coproc` as a program: `eval`
/// runs text the raw subshell scan cannot see, and `coproc` runs a
/// subshell. Parsed words already drop quotes and redirections, so
/// `'eval' …` and `eval>log …` count while `printf eval` does not.
/// Options after a wrapper (`command -p`, `command --`, `exec -a`) are
/// skipped too, so the scan fails closed on `command -p eval …`.
bool runsHiddenScope(const Simple[] commands)
{
    static immutable prefixes = ["!", "builtin", "command", "exec", "nohup", "time", "{", "if", "then", "else",
        "elif", "do", "while", "until"];
    foreach (cmd; commands)
        foreach (w; cmd.words)
        {
            if (isAssignment(w.text)) continue;
            auto b = basename(w.text);
            if (b == "eval" || b == "coproc") return true;
            if (!isAssignment(w.text) && !prefixes.canFind(b) && !w.text.startsWith("-")) break;
        }
    return false;
}

/// A resolved path operand.
private struct Resolved
{
    string path;
    bool glob;
}

/// Result of `resolve`: undeterminable, empty (expands to nothing), or a path.
private enum Res { err, none, some }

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
    /// When `base` is null only because a `cd` went to a literal path that
    /// does not exist yet (an earlier `mkdir` on the line may create it):
    /// every directory a relative redirect could then resolve against, the
    /// `cd` target and, should the `cd` fail, the directories before it.
    string[] maybeBases;
    /// Set once the line could make `maybeBases` wrong: a subshell (whose
    /// `cd` the shell undoes but this tracking does not), a `CDPATH` (which
    /// `cd` searches before the literal path), or a command before the `cd`
    /// that could plant a symlink at the missing target.
    bool directoryUncertain;
    /// The line names `CDPATH`, or the environment sets it: `cd` searches it
    /// before a relative target, even one that exists here, so a relative
    /// `cd` lands somewhere unknown.
    bool cdpathSet;
    /// The line names `HOME` (an assignment, `printf -v HOME`, `read HOME`,
    /// `declare HOME=…`): a bare `cd` and `~` may no longer go to the
    /// inherited home.
    bool homeUncertain;
    /// The line has a subshell or substitution: the shell undoes a `cd`
    /// made inside it, which this flat tracking can't, so any `cd` leaves
    /// the directory unknown. The caller sets it from the original command
    /// text (`hasSubshellSyntax`), since the rendered commands drop quotes.
    bool inSubshell;
    /// Set once the directory became unknown on this line. A later `cd`
    /// may be skipped (`popd`/`cd missing` failing before `&&`), so the
    /// directory stays unknown rather than trusting that `cd`.
    bool baseLost;
    /// Every directory the line has been in so far. A `cd` to an existing
    /// directory may itself be skipped (`false && cd x`), so when a later
    /// `cd` to a missing path fails the shell can be in any of them.
    string[] visited;

    void check(string raw, const Simple[] commands)
    {
        if (!matchFirst(raw, forkBomb()).empty) throw new Blocked("this looks like a fork bomb", destructiveHint);
        bool scanSql = false;
        if (raw.canFind("CDPATH") || environment.get("CDPATH", "").length)
            cdpathSet = true;
        if (raw.canFind("HOME")) homeUncertain = true;
        if (inSubshell || cdpathSet)
            directoryUncertain = true;
        foreach (cmd; commands)
        {
            foreach (r; cmd.redirects)
                if (writesFile(r)) deviceWrite(r.target.text);
            if (!cmd.words.length) continue;
            auto first = cmd.words[0];
            if (first.dynamic && !first.glob)
            {
                bool known;
                auto resolved = substitute(first.text, known).strip;
                if (!known) throw new Blocked(format("`%s` runs a command computed at run time", first.text), programHint(first.text));
                if (resolved != first.text)
                {
                    if (depth >= maxExpandDepth) throw new Blocked("commands nest too deeply to inspect", simplifyHint);
                    auto line = resolved;
                    foreach (w; cmd.words[1 .. $]) line ~= " " ~ w.text;
                    Simple[] reparsed;
                    try reparsed = expandAll(parse(line).orThrow!(m => new Exception(m)));
                    catch (Blocked rule) throw rule; // keep the rule's own hint
                    catch (Exception e) throw new Blocked(format("could not inspect `%s` (%s)", line, e.msg), simplifyHint);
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
            // Only the bare names are the builtins: `./cd` is any executable
            // (it could plant a symlink), so it takes the non-inert branch.
            switch (first.text == program ? program : "")
            {
            case "cd", "pushd": changeDir(args, program == "pushd"); break;
            case "popd": base = null; maybeBases = null; baseLost = true; break;
            default:
                // Only commands that cannot create a symlink or move a path
                // keep a missing `cd` target trustworthy (issue #599).
                static immutable inert = ["mkdir", "echo", "printf", "true", "false", "test", "[", ":", "pwd",
                    "ls", "cat", "export"];
                // Only the bare name counts: `./mkdir` is any executable.
                if (!inert.canFind(program) || first.text != program)
                {
                    if (base is null) baseLost = true;
                    // It could plant a symlink inside a candidate directory
                    // right now, so the candidates checked before it ran no
                    // longer bound where a relative write lands.
                    directoryUncertain = true;
                    maybeBases = null;
                }
                command(program, args);
            }
        }
        if (scanSql)
        {
            auto m = matchFirst(raw, destructiveSql());
            if (!m.empty) throw new Blocked(format("it runs destructive database statements (`%s`)", m.hit.strip), destructiveHint);
        }
    }

    void changeDir(const Word[] args, bool isPushd)
    {
        ptrdiff_t ti = -1;
        bool stackIndex = false;
        foreach (i, a; args)
        {
            // `pushd +N`/`-N` picks a directory-stack entry, not a path.
            // Quoting doesn't change that: `pushd '+1'` rotates the stack too.
            if (isPushd && a.text.length > 1 && (a.text[0] == '+' || a.text[0] == '-')
                && a.text[1 .. $].all!(ch => ch >= '0' && ch <= '9'))
                stackIndex = true;
            // `pushd -n` only edits the stack: the directory stays put, but
            // which one is no longer worth modelling, so it becomes unknown.
            // The shell parses options after quote removal, so `'-L'` is an
            // option too, and `--` ends them: the next word is the target.
            if (a.text == "--")
            {
                // The operand after `--` may still expand to `-` ($OLDPWD).
                if (i + 1 < args.length) { if (args[i + 1].dynamic || args[i + 1].glob) stackIndex = true; else ti = i + 1; }
                break;
            }
            // A word that expands at run time may turn into an option
            // (`cd "$O" /dev` with `O=-L`), so which word is the target is unknown.
            if (a.dynamic || a.glob) { stackIndex = true; break; }
            if (isPushd && a.text.startsWith("-") && a.text.length > 1 && a.text.canFind('n'))
                stackIndex = true;
            // Only `cd -L`, `-P`, `-e` and `pushd -n` are modelled: bash's
            // `pushd` rejects `-L`/`-P`/`-e` and stays put. Any other option
            // (`-Q`, `-@`) may make the shell reject the command or act
            // differently, so the directory becomes unknown (fail closed).
            if (a.text.startsWith("-") && a.text.length > 1
                && !a.text[1 .. $].all!(ch => isPushd ? ch == 'n' : (ch == 'L' || ch == 'P' || ch == 'e')))
            { stackIndex = true; break; }
            if (!(a.text.startsWith("-") && a.text.length > 1)) { ti = i; break; }
        }
        if (base !is null && !visited.canFind(base)) visited ~= base;
        string next;
        // A bare `pushd` swaps the top two stack entries.
        if (stackIndex || (ti < 0 && isPushd)) next = null;
        // An assignment to HOME anywhere on the line (`HOME=/dev cd`) moves
        // where a bare `cd` goes, so the inherited home no longer says.
        else if (ti < 0) next = (homeUncertain || ("HOME" in assigned)) ? null : home;
        else if (args[ti].text == "-") next = null;
        // Excess operands: bash fails with "too many arguments" and stays
        // put, zsh treats two as a substitution, so the result is unknown.
        else if (ti + 1 < args.length) next = null;
        // `cd` searches CDPATH before a relative target, even an existing one.
        else if (cdpathSet && !args[ti].text.startsWith("/")) next = null;
        else next = resolveDir(args[ti]);
        // A missing target behind a dangling symlink lands wherever the link
        // points once that exists, so it is not a literal path (issue #599).
        if (next !is null && !isDir(next) && resolveFully(next) != next) next = null;
        // `..` after a symlink (dangling now, or under `cd -P`) climbs from the
        // link's target, which the normalized path has already erased.
        if (next !is null && ti >= 0 && args[ti].text.pathSplitter.canFind("..")
            && (!isDir(next) || args[0 .. ti].any!(a => a.text.startsWith("-") && a.text != "--" && a.text.canFind('P'))))
            next = null;
        if (baseLost || inSubshell || next is null || (!isDir(next) && directoryUncertain))
        {
            base = null;
            maybeBases = null;
            baseLost = true;
        }
        else if (!isDir(next))
        {
            // Literal but missing: the write lands in `next` or, if the cd
            // fails, wherever it would have before (issue #599).
            string[] prior = base !is null ? [base] : maybeBases.dup;
            // After an earlier `cd`, a skipped one (`false && cd a; cd b`)
            // leaves later relative `cd`s resolved from a base not modelled
            // here, so the candidates are not a bound: fail closed.
            if (visited.any!(v => !prior.canFind(v)))
            {
                base = null;
                maybeBases = null;
                baseLost = true;
                return;
            }
            maybeBases = prior.length ? next ~ prior : null;
            base = null;
        }
        else if (maybeBases.length)
        {
            // An earlier missing `cd` may fail and skip this one (`&&`), so
            // the earlier candidates stay possible.
            maybeBases = next ~ maybeBases;
            base = null;
        }
        else
        {
            base = next;
            maybeBases = null;
        }
    }

    /// Whether `text` starts with a `~-`, `~+` or `~N` prefix: bash expands
    /// these to `$OLDPWD`, `$PWD` or a directory-stack entry, none of which
    /// the guard models, so the path is unknown.
    static bool stackTilde(string text) pure nothrow @nogc
    {
        if (!text.length || text[0] != '~') return false;
        size_t i = 1;
        if (i < text.length && (text[i] == '+' || text[i] == '-')) i++;
        else if (i == text.length || text[i] < '0' || text[i] > '9') return false;
        while (i < text.length && text[i] >= '0' && text[i] <= '9') i++;
        return i == text.length || text[i] == '/';
    }

    string resolveDir(const Word word)
    {
        bool known = true;
        string text = word.dynamic ? substitute(word.text, known) : word.text;
        if (!known || word.glob) return null;
        // An expansion to `-` means `$OLDPWD` to `cd`.
        if (text == "-") return null;
        text = expandHome(text);
        if (text is null) return null;
        string abs = text.startsWith("/") ? text : base is null ? null : joinPath(base, text);
        if (abs is null || processDependent(abs)) return null;
        return resolveSymlinks(abs);
    }

    /// Whether `abs` resolves through `/proc` (directly or via a symlink
    /// alias): `/proc/self/cwd` and friends name a different directory in
    /// the shell than in nano-coder, so the path is unknown (issue #599).
    /// A link loop counts too, since the walk cannot say where it lands.
    static bool processDependent(string abs)
    {
        static bool underProc(string p) pure nothrow @nogc { return p == "/proc" || p.startsWith("/proc/"); }
        bool hit = underProc(normalize(abs));
        auto resolved = resolveFully(abs, (string link, string target) { hit |= underProc(link) || underProc(target); });
        return hit || resolved is null || underProc(resolved);
    }

    /// Whether `text` is `~` or `~/...` while HOME is not the known inherited
    /// value: Bash still expands it, so the target is unknown, never absent.
    bool homeTildeUnknown(string text) pure
    {
        return (text == "~" || text.startsWith("~/")) && (home is null || homeUncertain || ("HOME" in assigned));
    }

    string expandHome(string text) pure
    {
        if (text == "~" || text.startsWith("~/"))
        {
            // `~` follows an assigned HOME too, which is not the inherited one.
            if (home is null || homeUncertain || ("HOME" in assigned)) return null;
            return home ~ text[1 .. $];
        }
        if (stackTilde(text)) return null;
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
            auto dir = mvTargetDir(args);
            if (dir !is null)
            {
                foreach (s; targets) protect(s, true, "mv");
                Word dest;
                dest.text = dir;
                protect(followSymlink(dest), false, "mv");
            }
            else if (targets.length)
            {
                foreach (s; targets[0 .. $ - 1]) protect(s, true, "mv");
                protect(followSymlink(targets[$ - 1]), false, "mv");
            }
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
                if (a.text.startsWith("of=")) deviceWrite(a.text[3 .. $]);
            break;
        case "shred", "blkdiscard":
            splitFlags(args, flags, targets);
            foreach (t; targets) deviceWrite(t.text);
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
        foreach (a; args[s .. $])
        {
            if (a.text.startsWith("-") || a.text == "(" || a.text == "!") break;
            starts ~= follow ? followSymlink(a) : Word(a.text, a.dynamic, a.glob, a.quoted, a.splits, a.assigns);
        }
        Word implicit;
        implicit.text = ".";
        if (!starts.length) starts = [follow ? followSymlink(implicit) : implicit];
        Word[] kept;
        foreach (w; starts)
        {
            Resolved r;
            if (resolve(w, r) != Res.none) kept ~= w;
        }
        if (!kept.length) kept = [implicit];
        if (narrowed)
        {
            foreach (st; kept)
            {
                Resolved r;
                if (resolve(st, r) == Res.err)
                    throw loopBlocked(format("`find -delete` start path `%s` expands a loop variable whose value cannot be "
                        ~ "determined", st.text));
            }
            foreach (st; kept)
            {
                Resolved r;
                if (resolve(st, r) == Res.some)
                {
                    auto what = catastrophicRoot(r.path);
                    if (what !is null)
                        throw new Blocked(format("`find -delete` under %s (%s) can remove protected files", what, r.path), destructiveHint);
                }
            }
            if (findPredicateReachesGit(args))
                foreach (st; kept)
                {
                    Resolved r;
                    if (resolve(st, r) == Res.some && containsGitDir(r.path))
                        throw new Blocked(format("`find -delete` under %s can recurse into a git repository's .git directory",
                            r.path), destructiveHint);
                }
        }
        else
            foreach (st; kept) protect(st, true, "find -delete");
    }

    void deviceWrite(string target)
    {
        if (target.canFind('`')) throw new Blocked(format("it redirects to `%s`, a target computed at run time", target), redirectHint(target));
        bool known = true;
        auto t = target.canFind('$') ? substitute(target, known) : target;
        if (!known) throw new Blocked(format("it redirects to `%s`, a target computed at run time", target), redirectHint(target));
        if (stackTilde(t) || homeTildeUnknown(t))
            throw new Blocked(format("it redirects to `%s`, a target computed at run time", target), redirectHint(target));
        string b;
        if (expandTilde(t).isAbsolute) b = cwd;
        else
        {
            if (base is null)
            {
                if (!maybeBases.length)
                    throw new Blocked(format("it redirects to `%s`, relative to a directory nano-coder can't determine", target), redirectHint(target));
                foreach (mb; maybeBases) deviceWriteAt(t, mb);
                return;
            }
            b = base;
        }
        deviceWriteAt(t, b);
    }

    /// Refuse to delete, move or recursively re-permission a catastrophic path.
    void protect(const Word word, bool protectCwd, string action)
    {
        Resolved r;
        final switch (resolve(word, r))
        {
        case Res.none: return;
        case Res.err:
            if (word.dynamic && referencesVars(word.text, loopBound))
                throw loopBlocked(format("cannot allow a loop: `%s %s` depends on a loop variable whose value nano-coder "
                    ~ "cannot determine after the loop (the shell leaves it holding the last iterated value)",
                    action, word.text));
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

    /// Follow a command-line symlink operand to its real path.
    Word followSymlink(const Word word)
    {
        Resolved r;
        if (resolve(word, r) == Res.some && !r.glob && isSymlink(r.path))
        {
            auto canon = canonicalize(r.path);
            if (canon !is null)
            {
                Word w;
                w.text = canon;
                return w;
            }
        }
        return Word(word.text, word.dynamic, word.glob, word.quoted, word.splits, word.assigns);
    }

    /// Resolve a path word: known variables and `~` substituted, unknown ones
    /// empty; a trailing all-wildcard component is a glob over its parent.
    private Res resolve(const Word word, out Resolved r)
    {
        if (word.dynamic && referencesVars(word.text, loopBound)) return Res.err;
        bool known = true;
        string text = word.dynamic ? substitute(word.text, known) : word.text;
        if (stackTilde(text))
            throw new Blocked(format("`%s` names `$OLDPWD`, `$PWD` or a directory-stack entry nano-coder can't determine",
                word.text), "Use an absolute path instead");
        if (homeTildeUnknown(text))
            throw new Blocked(format("`%s` expands `~` through a HOME nano-coder can't determine", word.text),
                "Use an absolute path instead");
        text = expandHome(text);
        if (text is null || !text.length) return Res.none;
        string b = base;
        if (b is null)
        {
            if (text.startsWith("/")) b = "/";
            else return Res.err;
        }
        auto raw = joinPath(b, text);
        auto path = text.endsWith("/") ? resolveSymlinks(raw) : resolveParent(raw);
        if (word.glob)
        {
            string[] prefix;
            foreach (part; components(text))
            {
                if (part.canFind('*') || part.canFind('?') || part.canFind('['))
                {
                    bool all_ = part.all!(c => c == '*' || c == '?' || c == '.');
                    auto par = resolveSymlinks(joinPath(b, fromComponents(prefix)));
                    r = all_ ? Resolved(par, true) : Resolved(path, false);
                    return Res.some;
                }
                prefix ~= part;
            }
        }
        r = Resolved(path, false);
        return Res.some;
    }

    /// Substitute variables; `known` is false when a value is not known
    /// (unset ones become empty, as the shell would make them).
    string substitute(string text, out bool known)
    {
        import std.process : environment;
        static re = ctRegex!(`\$\{([A-Za-z_][A-Za-z0-9_]*)(:?[?\-=+][^}]*)?\}|\$([A-Za-z_][A-Za-z0-9_]*)|\$\([^)]*\)|\$\(\.\.\.\)`);
        bool k = true;
        string replace(Captures)(Captures caps)
        {
            string name = caps[1].length ? caps[1] : caps[3];
            if (!name.length)
            {
                k = false;
                return "";
            }
            string value;
            bool have = false;
            if (auto a = name in assigned)
            {
                if (a.known) { value = a.value; have = true; }
                else { k = false; value = "__" ~ name ~ "__"; have = true; }
            }
            else if (name == "PWD") { if (base !is null) { value = base; have = true; } }
            else if (name == "HOME") { if (home !is null) { value = home; have = true; } }
            else
            {
                value = envGet(name);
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
        import std.regex : matchAll;
        string out_;
        size_t pos = 0;
        foreach (m; matchAll(text, re))
        {
            auto start = m.pre.length;
            out_ ~= text[pos .. start] ~ replace(m);
            pos = start + m.hit.length;
        }
        out_ ~= text[pos .. $];
        known = k;
        return out_;
    }

    void git(const Word[] args)
    {
        string dir = base !is null ? base : cwd;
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
